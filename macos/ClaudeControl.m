#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <libproc.h>
#import <Security/Security.h>
#import <sys/sysctl.h>
#import <signal.h>
#import <unistd.h>

@interface CCProcess : NSObject
@property pid_t pid;
@property pid_t parent;
@property uid_t uid;
@property uint64_t seconds;
@property uint64_t microseconds;
@property(copy) NSString *path;
@property(copy) NSArray<NSString *> *arguments;
@property(copy) NSString *reason;
@property BOOL protectedFromTermination;
@property BOOL unverified;
#ifdef CC_TESTING
@property(copy) NSString *fixtureIdentifier;
#endif
@end
@implementation CCProcess
@end

static BOOL CCRelativeClaudeAlias(NSString *script) {
    if (script.isAbsolutePath) return NO;
    return [script isEqualToString:@"claude"] || [script isEqualToString:@"./claude"] ||
        [script isEqualToString:@"node_modules/.bin/claude"] || [script hasSuffix:@"/node_modules/.bin/claude"];
}

static BOOL CCUnder(NSString *path, NSString *directory) {
    return [path hasPrefix:[directory stringByAppendingString:@"/"]];
}

// Inspect actual argv entries, never search a whole command line for “claude”.
static void CCWarning(NSMutableArray<NSString *> *warnings, NSString *warning) {
    if (warnings && ![warnings containsObject:warning]) [warnings addObject:warning];
}

static void CCReadWarning(pid_t pid, NSString *stage, int code, NSMutableArray *warnings) {
    if (!warnings) return;
    // ESRCH describes the original read attempt, even if teardown metadata is
    // briefly visible afterwards or this PID has already been reused.
    if (code == ESRCH) return;
    // A normal exit or zombie during a snapshot is not a coverage failure.
    struct proc_bsdinfo check = {0};
    errno = 0;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &check, sizeof(check)) == sizeof(check)) {
        if (check.pbi_status == SZOMB || check.pbi_uid != getuid()) return;
    } else if (kill(pid, 0) < 0 && errno == ESRCH) return;
    CCWarning(warnings, [NSString stringWithFormat:@"PID %d：无法读取%@（%s）；检查不完整。", pid, stage, strerror(code ?: EIO)]);
}

static NSArray<NSString *> *CCArgumentsWithWarnings(pid_t pid, NSMutableArray *warnings) {
    int query[] = {CTL_KERN, KERN_PROCARGS2, pid};
    size_t length = 0;
    errno = 0;
    if (sysctl(query, 3, NULL, &length, NULL, 0) != 0 || length <= sizeof(int)) {
        CCReadWarning(pid, @"脚本入口参数", errno, warnings); return @[];
    }
    NSMutableData *buffer = [NSMutableData dataWithLength:length];
    errno = 0;
    if (sysctl(query, 3, buffer.mutableBytes, &length, NULL, 0) != 0 || length <= sizeof(int)) {
        CCReadWarning(pid, @"脚本入口参数", errno, warnings); return @[];
    }
    const char *start = buffer.bytes, *end = start + length, *cursor = start + sizeof(int);
    int count = 0;
    memcpy(&count, start, sizeof(int));
    while (cursor < end && *cursor) cursor++;
    while (cursor < end && !*cursor) cursor++;
    NSMutableArray *result = [NSMutableArray array];
    for (int i = 0; i < count && cursor < end; i++) {
        const char *boundary = memchr(cursor, 0, (size_t)(end - cursor));
        if (!boundary) break;
        NSString *value = [[NSString alloc] initWithBytes:cursor length:(NSUInteger)(boundary - cursor) encoding:NSUTF8StringEncoding];
        [result addObject:value ?: @""];
        cursor = boundary + 1;
    }
    if (count <= 0 || result.count != (NSUInteger)count)
        CCReadWarning(pid, @"完整脚本入口参数", EIO, warnings);
    return result;
}

#ifdef CC_TESTING
static pid_t CCTestUnreadablePID = -1;
#endif

static CCProcess *CCReadProcessWithWarnings(pid_t pid, BOOL arguments, NSMutableArray *warnings) {
#ifdef CC_TESTING
    if (pid == CCTestUnreadablePID) return nil;
#endif
    struct proc_bsdinfo info = {0};
    errno = 0;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info)) {
        CCReadWarning(pid, @"进程身份", errno, warnings); return nil;
    }
    if (info.pbi_uid != getuid() || info.pbi_status == SZOMB) return nil;
    char executable[PROC_PIDPATHINFO_MAXSIZE] = {0};
    errno = 0;
    int pathLength = proc_pidpath(pid, executable, sizeof(executable));
    if (pathLength <= 0) {
        int code = errno;
        CCReadWarning(pid, @"可执行文件路径", code, warnings);
        if (code == ESRCH) return nil;
    }
    CCProcess *process = [CCProcess new];
    process.pid = pid;
    process.parent = info.pbi_ppid;
    process.uid = info.pbi_uid;
    process.seconds = info.pbi_start_tvsec;
    process.microseconds = info.pbi_start_tvusec;
    process.path = [[NSString alloc] initWithUTF8String:executable] ?: @"";
    if (pathLength > 0 && !process.path.length) CCReadWarning(pid, @"可执行文件路径编码", EIO, warnings);
    NSString *name = process.path.lastPathComponent.lowercaseString;
    BOOL runtime = [@[@"node", @"nodejs", @"bun"] containsObject:name];
    process.arguments = arguments && runtime ? CCArgumentsWithWarnings(pid, warnings) : @[];
    process.reason = @"";
    // Metadata, path and argv are separate kernel reads. Discard a PID that was
    // replaced while they were being read instead of mixing two identities.
    struct proc_bsdinfo after = {0};
    errno = 0;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &after, sizeof(after)) != sizeof(after)) {
        CCReadWarning(pid, @"复核进程身份", errno, warnings); return nil;
    }
    if (after.pbi_uid != info.pbi_uid || after.pbi_start_tvsec != info.pbi_start_tvsec ||
        after.pbi_start_tvusec != info.pbi_start_tvusec || after.pbi_status == SZOMB) return nil;
    process.parent = after.pbi_ppid;
    return process;
}

static CCProcess *CCReadProcess(pid_t pid, BOOL arguments) {
    return CCReadProcessWithWarnings(pid, arguments, nil);
}

static NSDictionary<NSNumber *, CCProcess *> *CCSnapshotWithWarnings(NSMutableArray *warnings) {
    // proc_listpids returns bytes; scope the enumeration to the current UID so
    // inaccessible system/other-user processes do not create spurious warnings.
    int size = proc_listpids(PROC_UID_ONLY, getuid(), NULL, 0);
    if (size <= 0) @throw [NSException exceptionWithName:@"ProcessScan" reason:@"无法读取当前用户的进程列表。" userInfo:nil];
    NSMutableData *buffer;
    int used = 0;
    BOOL complete = NO;
    for (NSUInteger attempt = 0; attempt < 4; attempt++) {
        size += 256 * (int)sizeof(pid_t);
        buffer = [NSMutableData dataWithLength:(NSUInteger)size];
        used = proc_listpids(PROC_UID_ONLY, getuid(), buffer.mutableBytes, size);
        if (used <= 0) @throw [NSException exceptionWithName:@"ProcessScan" reason:@"无法读取当前用户的进程列表。" userInfo:nil];
        if (used < size) { complete = YES; break; }
        size *= 2;
    }
    if (!complete) @throw [NSException exceptionWithName:@"ProcessScan" reason:@"进程列表持续变化，无法完成完整检查。" userInfo:nil];
    pid_t *pids = buffer.mutableBytes;
    NSMutableDictionary *snapshot = [NSMutableDictionary dictionary];
    for (int i = 0; i < used / (int)sizeof(pid_t); i++) {
        if (pids[i] <= 0) continue;
        CCProcess *process = CCReadProcessWithWarnings(pids[i], YES, warnings);
        if (process) snapshot[@(process.pid)] = process;
    }
    return snapshot;
}

static NSDictionary<NSNumber *, CCProcess *> *CCSnapshot(void) {
    return CCSnapshotWithWarnings(nil);
}

static BOOL CCSame(CCProcess *first, CCProcess *second) {
    return first && second && first.pid == second.pid && first.uid == second.uid &&
        first.seconds == second.seconds && first.microseconds == second.microseconds;
}

static BOOL CCBornNotBefore(CCProcess *child, CCProcess *parent) {
    // A snapshot is assembled from separate kernel reads. A recorded parent PID
    // may already belong to a newer process when the parent is read; never let
    // that replacement adopt a child that existed before it was created.
    if (!child || !parent || child.seconds == 0 || parent.seconds == 0 ||
        child.microseconds >= 1000000 || parent.microseconds >= 1000000) return NO;
    return child.seconds > parent.seconds ||
        (child.seconds == parent.seconds && child.microseconds >= parent.microseconds);
}

static BOOL CCClaudeScript(NSString *script) {
    NSString *entry = @"node_modules/@anthropic-ai/claude-code/cli.js";
    if ([script isEqualToString:entry] || [script hasSuffix:[@"/" stringByAppendingString:entry]]) return YES;
    // npm's bin/claude normally points to the actual Node script through a symlink.
    return script.isAbsolutePath && [[script stringByResolvingSymlinksInPath] hasSuffix:[@"/" stringByAppendingString:entry]];
}

static BOOL CCClaudeEntry(CCProcess *process, NSString *script, NSMutableArray *warnings) {
    if (CCClaudeScript(script)) return YES;
    if (!CCRelativeClaudeAlias(script)) return NO;
    // Neither this tool's cwd nor the process's current cwd establishes the
    // directory at exec time: the process may have changed it after startup.
    CCWarning(warnings, [NSString stringWithFormat:@"PID %d：相对 Claude alias 无法确认启动时目录；未据此自动结束进程，检查不完整。", process.pid]);
    return NO;
}

static BOOL CCClaudeRuntimeTitle(CCProcess *process) {
    return [@[@"claude", @"claude-code"] containsObject:process.arguments.firstObject ?: @""];
}

static NSString *CCUncertainNode(CCProcess *process, NSMutableArray *warnings) {
    BOOL clue = CCClaudeRuntimeTitle(process);
    for (NSString *argument in process.arguments) {
        if (![argument hasPrefix:@"-"] && (CCClaudeScript(argument) || CCRelativeClaudeAlias(argument))) { clue = YES; break; }
    }
    if (clue) CCWarning(warnings, [NSString stringWithFormat:@"PID %d：该 Node/Bun 启动方式或标题无法完整识别；未据此自动结束进程，检查不完整。", process.pid]);
    return nil;
}

// Check the running code itself. Do not launch the executable or ask the network
// for trust information. The identifier is meaningful only after team validation.
static NSString *CCVerifiedIdentifier(CCProcess *process) {
#ifdef CC_TESTING
    if (process.fixtureIdentifier) return process.fixtureIdentifier;
#endif
    static SecRequirementRef publisher;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SecRequirementCreateWithString(CFSTR("anchor apple generic and certificate leaf[subject.OU] = \"Q6L2SF6YDW\""),
                                       kSecCSDefaultFlags, &publisher);
    });
    if (!publisher) return nil;
    NSDictionary *attributes = @{(__bridge NSString *)kSecGuestAttributePid: @(process.pid)};
    SecCodeRef code = NULL;
    if (SecCodeCopyGuestWithAttributes(NULL, (__bridge CFDictionaryRef)attributes, kSecCSDefaultFlags, &code)) return nil;
    CFDictionaryRef info = NULL;
    if (SecCodeCheckValidity(code, kSecCSNoNetworkAccess, publisher) == errSecSuccess)
        SecCodeCopySigningInformation(code, kSecCSDefaultFlags, &info);
    CFRelease(code);
    NSDictionary *metadata = CFBridgingRelease(info);
    return metadata[(__bridge NSString *)kSecCodeInfoIdentifier];
}

static NSString *const CCDesktopID = @"com.anthropic.claudefordesktop";
static NSString *const CCDuetID = @"com.anthropic.aibo.macOS";
static NSString *const CCDesktopKind = @"Claude 桌面版";
static NSString *const CCDuetKind = @"Claude Duet";
static NSString *const CCCodeKind = @"Claude Code";
static NSString *const CCChildKind = @"Claude 子进程";

static NSString *CCNativeReason(CCProcess *process, NSMutableArray *warnings) {
    NSString *path = process.path, *name = path.lastPathComponent.lowercaseString;
    BOOL desktop = [path containsString:@"/Claude.app/Contents/"];
    BOOL duet = [path containsString:@"/Claude Duet.app/Contents/"];
    BOOL claudeName = [name isEqualToString:@"claude"];
    BOOL aiboName = [name isEqualToString:@"aibo"];
    NSString *home = NSHomeDirectory();
    NSString *support = [home stringByAppendingPathComponent:@"Library/Application Support/Claude"];
    BOOL code = CCUnder(path, [home stringByAppendingPathComponent:@".local/share/claude/versions"]) ||
        CCUnder(path, [support stringByAppendingPathComponent:@"claude-code"]) ||
        CCUnder(path, [support stringByAppendingPathComponent:@"claude-code-fixed"]) ||
        CCUnder(path, [support stringByAppendingPathComponent:@"claude-code-spare"]);
    if (!desktop && !duet && !code && !claudeName && !aiboName) return nil;
    NSString *identifier = CCVerifiedIdentifier(process);
    if (identifier.length) {
        if ([identifier isEqualToString:CCDuetID]) return CCDuetKind;
        if ([identifier isEqualToString:CCDesktopID]) return CCDesktopKind;
        if ([identifier isEqualToString:@"com.anthropic.claude-code"]) return CCCodeKind;
        // Helpers, including the crash reporter, can have their own identifiers.
        if (duet && !aiboName) return CCDuetKind;
        if (desktop && !claudeName) return CCDesktopKind;
        if (code || (claudeName && [identifier.lowercaseString isEqualToString:@"claude"])) return CCCodeKind;
    }
    process.unverified = YES;
    // Apps may exit while their signatures are being inspected.
#ifdef CC_TESTING
    if (!process.fixtureIdentifier)
#endif
    {
        if (kill(process.pid, 0) < 0 && errno == ESRCH) return nil;
    }
    CCWarning(warnings, [NSString stringWithFormat:@"PID %d（%@）无法离线核实应用身份，已跳过。请手动确认该进程。",
                         process.pid, path.lastPathComponent]);
    return nil;
}

static NSString *CCRootReasonWithWarnings(CCProcess *process, NSMutableArray *warnings) {
    NSString *path = process.path;
    process.unverified = NO;
    NSString *native = CCNativeReason(process, warnings);
    if (native || process.unverified) return native;
    NSString *name = path.lastPathComponent.lowercaseString;
    if (![@[@"node", @"nodejs", @"bun"] containsObject:name]) return nil;
    NSSet *optionsWithValue = [NSSet setWithArray:@[@"-r", @"--require", @"--import", @"--loader", @"--experimental-loader", @"--conditions", @"-C", @"--icu-data-dir", @"--openssl-config", @"--title", @"--redirect-warnings", @"--trace-event-categories", @"--trace-event-file-pattern", @"--env-file", @"--env-file-if-exists", @"--watch-path", @"--cpu-prof-dir", @"--cpu-prof-name", @"--heap-prof-dir", @"--heap-prof-name", @"--snapshot-blob", @"--report-directory", @"--report-filename", @"--inspect-port", @"--unhandled-rejections", @"--dns-result-order"]];
    NSSet *booleanOptions = [NSSet setWithArray:@[@"--enable-source-maps", @"--no-warnings", @"--trace-warnings", @"--trace-deprecation", @"--no-deprecation", @"--throw-deprecation", @"--pending-deprecation", @"--preserve-symlinks", @"--preserve-symlinks-main", @"--expose-gc", @"--experimental-vm-modules", @"--experimental-modules", @"--experimental-strip-types", @"--experimental-transform-types", @"--inspect", @"--inspect-brk", @"--cpu-prof", @"--heap-prof", @"--watch", @"--hot", @"--smol", @"--silent", @"--no-clear-screen", @"--trace-uncaught", @"--abort-on-uncaught-exception"]];
    NSSet *inlineValueOptions = [NSSet setWithArray:@[@"--inspect", @"--inspect-brk", @"--max-old-space-size", @"--max-semi-space-size", @"--stack-size", @"--stack-trace-limit"]];
    BOOL bunRun = [name isEqualToString:@"bun"] && process.arguments.count > 1 && [process.arguments[1] isEqualToString:@"run"];
    for (NSUInteger i = bunRun ? 2 : 1; i < process.arguments.count; i++) {
        NSString *argument = process.arguments[i];
        if (!argument.length) continue; // process.title may overwrite the original argv buffer.
        if ([argument hasPrefix:@"-e"] || [argument hasPrefix:@"-p"] ||
            [@[@"--eval", @"--print", @"--run", @"--test", @"--check", @"-c"] containsObject:argument] ||
            [argument hasPrefix:@"--eval="] || [argument hasPrefix:@"--print="] || [argument hasPrefix:@"--run="]) return nil;
        if ([argument isEqualToString:@"--"]) {
            if (i + 1 >= process.arguments.count) return CCUncertainNode(process, warnings);
            NSString *entry = process.arguments[i + 1];
            if (bunRun && !entry.isAbsolutePath && ![entry hasPrefix:@"./"]) return CCUncertainNode(process, warnings);
            return CCClaudeEntry(process, entry, warnings) ? @"Claude Code（Node）" : nil;
        }
        if ([optionsWithValue containsObject:argument]) { i++; continue; }
        if ([argument hasPrefix:@"-"]) {
            if ([booleanOptions containsObject:argument] || ([argument hasPrefix:@"-r"] && argument.length > 2)) continue;
            NSRange equals = [argument rangeOfString:@"="];
            if ([argument hasPrefix:@"--"] && equals.location != NSNotFound) {
                NSString *key = [argument substringToIndex:equals.location];
                if ([optionsWithValue containsObject:key] || [inlineValueOptions containsObject:key]) continue;
            }
            // An unknown option may consume the next argv entry. Guessing could
            // mistake an option value for the program being executed.
            return CCUncertainNode(process, warnings);
        }
        // Bun's package-script lookup can take precedence for an unqualified
        // relative name. Require an explicit file before authorizing a root.
        if (bunRun && !argument.isAbsolutePath && ![argument hasPrefix:@"./"]) return CCUncertainNode(process, warnings);
        if (CCClaudeEntry(process, argument, warnings)) return @"Claude Code（Node）";
        return CCClaudeRuntimeTitle(process) ? CCUncertainNode(process, warnings) : nil;
    }
    return CCUncertainNode(process, warnings);
}

static NSString *CCRootReason(CCProcess *process) {
    return CCRootReasonWithWarnings(process, nil);
}

static NSSet<NSNumber *> *CCProtectedWithWarnings(NSDictionary<NSNumber *, CCProcess *> *snapshot, NSMutableArray *warnings) {
    NSMutableSet *protected = [NSMutableSet setWithObjects:@0, @1, nil];
    pid_t cursor = getpid();
    while (cursor > 1 && ![protected containsObject:@(cursor)]) {
        [protected addObject:@(cursor)];
        CCProcess *process = snapshot[@(cursor)];
        if (process) { cursor = process.parent; continue; }
        // An ancestor can belong to another UID and therefore be absent from the
        // scoped snapshot. Read only its ancestry metadata, never its arguments.
        struct proc_bsdinfo ancestor = {0};
        if (proc_pidinfo(cursor, PROC_PIDTBSDINFO, 0, &ancestor, sizeof(ancestor)) == sizeof(ancestor)) {
            cursor = ancestor.pbi_ppid;
        } else {
            CCWarning(warnings, @"无法完整确认工具的祖先进程；为避免误关当前终端，已保护本次所有匹配进程。");
            [protected addObject:@(-1)]; // Sentinel: protect captured targets absent from this snapshot too.
            [protected addObjectsFromArray:snapshot.allKeys];
            break;
        }
    }
    return protected;
}

static BOOL CCIsProtected(NSSet<NSNumber *> *protected, pid_t pid) {
    return [protected containsObject:@(-1)] || [protected containsObject:@(pid)];
}

static NSSet<NSNumber *> *CCProtected(NSDictionary<NSNumber *, CCProcess *> *snapshot) {
    return CCProtectedWithWarnings(snapshot, nil);
}

static void CCExpandWithWarnings(NSDictionary<NSNumber *, CCProcess *> *snapshot,
                                 NSMutableDictionary<NSNumber *, CCProcess *> *targets,
                                 NSMutableArray *warnings) {
    NSSet *protected = CCProtectedWithWarnings(snapshot, warnings);
    for (NSNumber *pid in targets.allKeys) {
        CCProcess *previous = targets[pid], *current = snapshot[pid];
        // Apply the current protection decision even when a later identity read
        // fails and the prior record must be retained until coverage recovers.
        previous.protectedFromTermination = CCIsProtected(protected, previous.pid);
        if (!current) {
            // A transient read failure must not erase a captured child. A second
            // identity read distinguishes an exit/reuse from incomplete coverage.
            current = CCReadProcessWithWarnings(previous.pid, YES, warnings);
            if (!current) {
                if (kill(previous.pid, 0) < 0 && errno == ESRCH) [targets removeObjectForKey:pid];
                else previous.protectedFromTermination = YES;
                continue;
            }
            // A record recovered outside the main snapshot needs the same trust check.
            if (CCSame(previous, current)) {
                CCNativeReason(current, warnings);
                if (current.unverified) { [targets removeObjectForKey:pid]; continue; }
            }
        }
        if (!CCSame(previous, current)) { [targets removeObjectForKey:pid]; continue; }
        // An exec() keeps the same process identity while changing the executable.
        current.reason = previous.reason;
        current.protectedFromTermination = CCIsProtected(protected, current.pid);
        targets[pid] = current;
    }
    for (CCProcess *process in snapshot.allValues) {
        NSString *reason = CCRootReasonWithWarnings(process, warnings);
        if (process.unverified) {
            [targets removeObjectForKey:@(process.pid)];
            continue;
        }
        if (reason) {
            process.reason = reason;
            process.protectedFromTermination = CCIsProtected(protected, process.pid);
            targets[@(process.pid)] = process;
        }
    }
    BOOL changed;
    do {
        changed = NO;
        for (CCProcess *process in snapshot.allValues) {
            CCProcess *parent = targets[@(process.parent)];
            if (process.unverified || !parent || parent.protectedFromTermination || !CCSame(parent, snapshot[@(parent.pid)]) ||
                !CCBornNotBefore(process, parent) || targets[@(process.pid)] || CCIsProtected(protected, process.pid)) continue;
            process.reason = CCChildKind;
            process.protectedFromTermination = NO;
            targets[@(process.pid)] = process;
            changed = YES;
        }
    } while (changed);
}

static void CCExpand(NSDictionary<NSNumber *, CCProcess *> *snapshot,
                     NSMutableDictionary<NSNumber *, CCProcess *> *targets) {
    CCExpandWithWarnings(snapshot, targets, nil);
}

static NSArray<CCProcess *> *CCAliveWithWarnings(NSDictionary<NSNumber *, CCProcess *> *targets, NSMutableArray *warnings) {
    NSMutableArray *alive = [NSMutableArray array];
    for (CCProcess *process in targets.allValues) {
        CCProcess *current = CCReadProcessWithWarnings(process.pid, NO, warnings);
        if (CCSame(process, current)) [alive addObject:process];
    }
    return [alive sortedArrayUsingComparator:^NSComparisonResult(CCProcess *a, CCProcess *b) {
        return [@(a.pid) compare:@(b.pid)];
    }];
}

static NSArray<CCProcess *> *CCAlive(NSDictionary<NSNumber *, CCProcess *> *targets) {
    return CCAliveWithWarnings(targets, nil);
}

static void CCRefresh(NSMutableDictionary<NSNumber *, CCProcess *> *targets, NSMutableArray *warnings) {
    // Retain exited parents' captured children, and discover new children before a signal.
    CCExpandWithWarnings(CCSnapshotWithWarnings(warnings), targets, warnings);
    // Only identities and display metadata survive between UI actions.
    for (CCProcess *process in targets.allValues) process.arguments = @[];
}

static NSUInteger CCClosableCount(NSArray<CCProcess *> *processes) {
    NSUInteger count = 0;
    for (CCProcess *process in processes) if (!process.protectedFromTermination) count++;
    return count;
}

// Refreshes may discover new launches or PID replacements. They are visible in
// the results, but only an identity selected for this action may be signalled.
static BOOL CCEligible(CCProcess *expected, CCProcess *current) {
    return CCSame(expected, current) && !current.protectedFromTermination &&
        current.path.length && [expected.path isEqualToString:current.path];
}

static void CCWait(NSMutableDictionary<NSNumber *, CCProcess *> *targets,
                   NSDictionary<NSNumber *, CCProcess *> *eligible,
                   NSTimeInterval seconds, NSMutableArray *warnings) {
    if (!eligible.count) return;
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (end.timeIntervalSinceNow > 0) {
        // Let a signalled process finish teardown before querying argv again.
        // KERN_PROCARGS2 can return EINVAL while the PID is still present.
        [NSThread sleepForTimeInterval:0.15];
        CCRefresh(targets, warnings);
        BOOL waiting = NO;
        for (CCProcess *process in CCAliveWithWarnings(targets, warnings)) {
            if (CCEligible(eligible[@(process.pid)], process)) { waiting = YES; break; }
        }
        if (!waiting) return;
    }
}

static NSUInteger CCDepth(CCProcess *process, NSDictionary<NSNumber *, CCProcess *> *targets) {
    NSMutableSet *visited = [NSMutableSet set];
    NSUInteger depth = 0;
    while (process && ![visited containsObject:@(process.pid)]) {
        [visited addObject:@(process.pid)];
        process = targets[@(process.parent)];
        if (process) depth++;
    }
    return depth;
}

static NSArray<CCProcess *> *CCSignalOrder(NSArray<CCProcess *> *alive,
                                         NSDictionary<NSNumber *, CCProcess *> *targets) {
    return [alive sortedArrayUsingComparator:^NSComparisonResult(CCProcess *a, CCProcess *b) {
        NSUInteger left = CCDepth(a, targets), right = CCDepth(b, targets);
        if (left != right) return left > right ? NSOrderedAscending : NSOrderedDescending;
        return [@(b.pid) compare:@(a.pid)];
    }];
}

static NSDictionary<NSNumber *, CCProcess *> *CCSignal(
    NSMutableDictionary<NSNumber *, CCProcess *> *targets,
    NSDictionary<NSNumber *, CCProcess *> *eligible, int value,
    NSMutableArray<NSString *> *errors, NSMutableArray *warnings) {
    if (!eligible.count) return @{};
    NSMutableDictionary *sent = [NSMutableDictionary dictionary];
    CCRefresh(targets, warnings);
    // Children first reduces orphaning when their parent exits after a signal.
    for (CCProcess *process in CCSignalOrder(CCAliveWithWarnings(targets, warnings), targets)) {
        if (!CCEligible(eligible[@(process.pid)], process)) continue;
        // Check PID + UID + birth time immediately before signalling (PID reuse).
        CCProcess *now = CCReadProcessWithWarnings(process.pid, NO, warnings);
        if (!CCSame(process, now)) continue;
        if (!now.path.length || ![process.path isEqualToString:now.path]) {
            CCWarning(warnings, [NSString stringWithFormat:@"PID %d 的程序路径已变化或无法确认，已跳过本次信号。", process.pid]);
            continue;
        }
        if (kill(process.pid, value) == 0) {
            sent[@(process.pid)] = process;
        } else if (errno != ESRCH) {
            [errors addObject:[NSString stringWithFormat:@"PID %d：%s", process.pid, strerror(errno)]];
        }
    }
    return sent;
}

static NSDictionary *CCResult(NSArray<CCProcess *> *processes, NSUInteger before, NSArray *errors, NSArray *warnings) {
    NSMutableArray *rows = [NSMutableArray array];
    for (CCProcess *process in processes) {
        [rows addObject:@{@"pid": @(process.pid), @"parent_pid": @(process.parent),
                          @"type": process.reason ?: @"Claude", @"executable": process.path ?: @"",
                          @"protected": process.protectedFromTermination ? @YES : @NO}];
    }
    BOOL confirmed = processes.count == 0 && errors.count == 0 && warnings.count == 0;
    return @{@"initial_count": @(before), @"remaining_count": @(processes.count),
             @"protected_count": @(processes.count - CCClosableCount(processes)),
             @"closable_count": @(CCClosableCount(processes)),
             @"scan_complete": warnings.count == 0 ? @YES : @NO,
             @"success": @(confirmed), @"confirmed_closed": @(confirmed), @"network_isolation": @NO,
             @"scope": @"current_user", @"processes": rows, @"errors": errors ?: @[],
             @"warnings": warnings ?: @[]};
}

static NSDictionary *CCCheckTracked(NSMutableDictionary<NSNumber *, CCProcess *> *targets) {
    NSMutableArray *warnings = [NSMutableArray array];
    CCRefresh(targets, warnings);
    NSArray *alive = CCAliveWithWarnings(targets, warnings);
    return CCResult(alive, alive.count, @[], warnings);
}

static NSDictionary *CCCheck(void) {
    return CCCheckTracked([NSMutableDictionary dictionary]);
}

// Observe only. Newly restarted apps should be shown for an explicit retry.
static void CCObserveRestarts(NSMutableDictionary<NSNumber *, CCProcess *> *targets, NSMutableArray *warnings) {
    for (NSUInteger pass = 0; pass < 3; pass++) {
        [NSThread sleepForTimeInterval:pass == 0 ? 0.5 : 1.0];
        CCRefresh(targets, warnings);
    }
}

static NSDictionary *CCCloseTracked(NSMutableDictionary<NSNumber *, CCProcess *> *targets) {
    NSMutableArray *errors = [NSMutableArray array];
    NSMutableArray *warnings = [NSMutableArray array];
    CCRefresh(targets, warnings);
    NSArray *initial = CCAliveWithWarnings(targets, warnings);
    NSUInteger before = initial.count;
    NSMutableDictionary *eligible = [NSMutableDictionary dictionary];
    for (CCProcess *process in initial) {
        if (!process.protectedFromTermination && process.path.length) eligible[@(process.pid)] = process;
    }
    // Only ask already-running Claude applications to quit; never launch Claude to quit it.
    BOOL askedToQuit = NO;
    for (NSString *appID in @[CCDesktopID, CCDuetID]) {
        for (NSRunningApplication *application in [NSRunningApplication runningApplicationsWithBundleIdentifier:appID]) {
            CCProcess *captured = eligible[@(application.processIdentifier)];
            if (captured && !captured.protectedFromTermination &&
                [captured.reason isEqualToString:[appID isEqualToString:CCDuetID] ? CCDuetKind : CCDesktopKind] &&
                CCEligible(captured, CCReadProcessWithWarnings(captured.pid, NO, warnings))) {
                if ([application terminate]) askedToQuit = YES;
            }
        }
    }
    if (askedToQuit) CCWait(targets, eligible, 2.0, warnings);
    NSDictionary *requested = CCSignal(targets, eligible, SIGTERM, errors, warnings);
    CCWait(targets, requested, 3.0, warnings);
    // Never escalate a newly discovered identity straight to SIGKILL.
    NSDictionary *forced = CCSignal(targets, requested, SIGKILL, errors, warnings);
    CCWait(targets, forced, 0.8, warnings);
    CCObserveRestarts(targets, warnings);
    NSArray *remaining = CCAliveWithWarnings(targets, warnings);
    return CCResult(remaining, before, errors, warnings);
}

static NSDictionary *CCClose(void) {
    return CCCloseTracked([NSMutableDictionary dictionary]);
}

static NSString *CCDetails(NSDictionary *result) {
    NSMutableArray *lines = [NSMutableArray array];
    [lines addObjectsFromArray:result[@"errors"] ?: @[]];
    [lines addObjectsFromArray:result[@"warnings"] ?: @[]];
    for (NSDictionary *row in result[@"processes"]) {
        [lines addObject:[NSString stringWithFormat:@"PID %@ · %@%@\n%@", row[@"pid"], row[@"type"],
                          [row[@"protected"] boolValue] ? @"（已保护）" : @"", row[@"executable"]]];
    }
    return [lines componentsJoinedByString:@"\n\n"];
}

static NSDictionary *CCGroupCounts(NSDictionary *result) {
    NSMutableDictionary *counts = [NSMutableDictionary dictionary];
    for (NSDictionary *row in result[@"processes"]) {
        NSString *type = row[@"type"];
        NSString *key = [type hasPrefix:CCCodeKind] ? CCCodeKind : type;
        counts[key] = @([counts[key] unsignedIntegerValue] + 1);
    }
    return counts;
}

#import "ControlWindow.m"

typedef NS_ENUM(NSInteger, CCMode) { CCModeCheck, CCModeClose, CCModeStatus, CCModeInvalid };

// Closing interrupts work, so it must be requested explicitly. A mistyped option
// must stop here instead of falling through to any action.
static CCMode CCModeFromArguments(NSArray<NSString *> *arguments) {
    NSString *option = nil;
    for (NSUInteger i = 1; i < arguments.count; i++) {
        // LaunchServices can add a process serial number when first opening a downloaded app.
        if ([arguments[i] hasPrefix:@"-psn_"]) continue;
        if (option) return CCModeInvalid;
        option = arguments[i];
    }
    if (!option) return CCModeCheck;
    if ([option isEqualToString:@"--close"]) return CCModeClose;
    if ([option isEqualToString:@"--status"]) return CCModeStatus;
    return CCModeInvalid;
}

#ifndef CC_TESTING
int main(int argc, const char *argv[]) {
    @autoreleasepool {
        CCMode mode = CCModeFromArguments(NSProcessInfo.processInfo.arguments);
        if (mode == CCModeInvalid) {
            fprintf(stderr, "无法识别的参数。用法：ClaudeControl [--close | --status]\n");
            return 64;
        }
        if (mode == CCModeStatus) {
            @try {
                NSDictionary *result = CCCheck();
                NSData *data = [NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingPrettyPrinted error:nil];
                puts([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding].UTF8String);
                return [result[@"scan_complete"] boolValue] ? 0 : 2;
            } @catch (NSException *exception) { fprintf(stderr, "%s\n", exception.reason.UTF8String); return 1; }
        }
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        __attribute__((objc_precise_lifetime)) CCDelegate *delegate = [CCDelegate new];
        delegate.close = mode == CCModeClose;
        NSApp.delegate = delegate;
        [NSApp run];
    }
    return 0;
}
#endif
