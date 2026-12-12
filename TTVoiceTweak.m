//
//  TTVoiceTweak.m — TT语音 6.90.0 增强模块 v12
//
//  v12 修的是一处真实崩溃（v10/v11 第一次启动闪退的同一个根因）：
//    崩溃栈：Swift.UnsafeBufferPointer.baseAddress → abort
//            ← HookOne + 544 ← ScanAndHook + 896
//    即在「给某个 Swift 类装 hook」时触发 Swift 运行时断言。此时还没改过任何
//    App 行为，所以闪退与「拦截/吞方法」无关，之前的猜测全部作废。
//    修法两条（缺一不可）：
//      1. 扫描阶段跳过所有 Swift 类（类名含 '.'），连 class_copyMethodList 都不调；
//      2. HookOne 不再使用 NSMethodSignature（它会走进 Swift 桥接），
//         改为直接解析 method_getTypeEncoding 的纯 C 类型串。
//
//  面板重做为两级：
//      一级 seg：[功能] [日志]
//        功能：增强开关（去广告/防撤回/版本伪装）+ 维护（重新扫描/清崩溃日志/复制）
//        日志：二级筛选（全部/核心/扫描/去广告/防撤回/崩溃）+ 文本视图
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <string.h>
#import <stdio.h>
#import <unistd.h>
#import <fcntl.h>
#import <signal.h>
#import <time.h>
#import <execinfo.h>
#import <mach-o/dyld.h>
#include <stdarg.h>

#pragma mark - 功能定义

typedef NS_ENUM(NSInteger, TTFeature) {
    FCore = 0,
    FAd,
    FRevoke,
    FSpoof,
    FScan,
    FCount
};

static NSString *FName(TTFeature f) {
    switch (f) {
        case FCore:   return @"核心";
        case FAd:     return @"去广告";
        case FRevoke: return @"防撤回";
        case FSpoof:  return @"版本伪装";
        case FScan:   return @"扫描";
        default:      return @"其他";
    }
}

static NSUInteger FCap(TTFeature f) {
    switch (f) {
        case FCore:   return 120;
        case FAd:     return 70;
        case FRevoke: return 70;
        case FSpoof:  return 30;
        default:      return 50;
    }
}

static NSString *const kAdKey    = @"ttvc_feat_ad";
static NSString *const kRevKey   = @"ttvc_feat_revoke";
static NSString *const kSpoofKey = @"ttvc_feat_spoof";
static NSString *const kScanOff  = @"ttvc_scan_off";
static NSString *const kBuildKey = @"ttvc_build";

static const NSInteger kBuildNo = 12;

static NSMutableArray *gLogs[FCount];
static NSUInteger      gHits[FCount];
static NSUInteger      gSkips[FCount];
static NSObject       *gLock;
static CFAbsoluteTime  gT0;
static BOOL            gSafeMode;
static BOOL            gScanRunning;

static NSString *TS(void) {
    if (gT0 <= 0) return @"[  0.000]";
    return [NSString stringWithFormat:@"[%7.3f]", CFAbsoluteTimeGetCurrent() - gT0];
}

static BOOL FeatOn(NSString *key, BOOL def) {
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:key];
    return v ? [v boolValue] : def;
}

static void FeatSet(NSString *key, BOOL on) {
    [[NSUserDefaults standardUserDefaults] setObject:@(on) forKey:key];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

static BOOL FeatureEnabled(TTFeature f) {
    switch (f) {
        case FAd:     return FeatOn(kAdKey, YES);
        case FRevoke: return FeatOn(kRevKey, NO);
        case FSpoof:  return FeatOn(kSpoofKey, NO);
        default:      return YES;
    }
}

static void TLog(TTFeature f, NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    if (!body) return;
    NSString *line = [NSString stringWithFormat:@"%@ %@", TS(), body];

    if (!gLock) gLock = [NSObject new];
    @synchronized (gLock) {
        if (!gLogs[f]) gLogs[f] = [NSMutableArray array];
        [gLogs[f] addObject:line];
        while (gLogs[f].count > FCap(f)) [gLogs[f] removeObjectAtIndex:0];
    }
    if (gHits[f] < 400) NSLog(@"[TTV/%@] %@", FName(f), line);
}

static NSArray *FCopyLogs(TTFeature f) {
    if (!gLock) gLock = [NSObject new];
    @synchronized (gLock) {
        return gLogs[f] ? [gLogs[f] copy] : @[];
    }
}

#pragma mark - 崩溃自证

static int    gCrashFd = -1;
static char   gCrashPathBuf[1024];

static const char *CrashLogPathC(void) {
    if (gCrashPathBuf[0]) return gCrashPathBuf;
    @autoreleasepool {
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                             NSUserDomainMask, YES) firstObject];
        if (!docs.length) docs = NSTemporaryDirectory();
        NSString *p = [docs stringByAppendingPathComponent:@"ttv_crash.log"];
        strncpy(gCrashPathBuf, p.UTF8String ?: "/tmp/ttv_crash.log", sizeof(gCrashPathBuf) - 1);
    }
    return gCrashPathBuf;
}

static NSString *CrashLogPath(void) {
    return [NSString stringWithUTF8String:CrashLogPathC()];
}

static void CrashWriteRaw(const char *s, size_t n) {
    if (gCrashFd >= 0 && s && n) { write(gCrashFd, s, n); fsync(gCrashFd); }
}

static void CrashWriteStr(NSString *s) {
    if (!s.length) return;
    const char *c = s.UTF8String;
    if (c) CrashWriteRaw(c, strlen(c));
}

static void TTExceptionHandler(NSException *e) {
    @autoreleasepool {
        CrashWriteStr([NSString stringWithFormat:
            @"\n===== ObjC 异常 =====\ntime=%ld\nname=%@\nreason=%@\n栈:\n%@\n",
            (long)time(NULL), e.name, e.reason,
            [[e callStackSymbols] componentsJoinedByString:@"\n"]]);
    }
}

static void TTSignalHandler(int sig, siginfo_t *info, void *ctx) {
    char buf[512];
    int n = snprintf(buf, sizeof buf,
                     "\n===== 信号 %d (%s) =====\ntime=%ld\nsi_addr=%p\nslide=%p\n栈:\n",
                     sig,
                     sig == SIGSEGV ? "SIGSEGV" :
                     sig == SIGBUS  ? "SIGBUS"  :
                     sig == SIGABRT ? "SIGABRT" :
                     sig == SIGILL  ? "SIGILL"  :
                     sig == SIGTRAP ? "SIGTRAP" : "other",
                     (long)time(NULL), (void *)(info ? info->si_addr : 0),
                     (void *)_dyld_get_image_vmaddr_slide(0));
    CrashWriteRaw(buf, (size_t)n);

    void *bt[48];
    int cnt = backtrace(bt, 48);
    if (cnt > 0 && gCrashFd >= 0) backtrace_symbols_fd(bt, cnt, gCrashFd);

    if (gCrashFd >= 0) fsync(gCrashFd);
    signal(sig, SIG_DFL);
    raise(sig);
}

static void InstallCrashCatcher(void) {
    gCrashFd = open(CrashLogPathC(), O_WRONLY | O_CREAT | O_APPEND, 0644);

    NSSetUncaughtExceptionHandler(&TTExceptionHandler);

    static char gAltStack[SIGSTKSZ * 2];
    stack_t ss;
    ss.ss_sp = gAltStack;
    ss.ss_size = sizeof gAltStack;
    ss.ss_flags = 0;
    sigaltstack(&ss, NULL);

    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = TTSignalHandler;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    int sigs[] = {SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGTRAP, SIGFPE};
    for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) sigaction(sigs[i], &sa, NULL);
}

static NSString *ReadCrashTail(NSUInteger maxChars) {
    NSData *d = [NSData dataWithContentsOfFile:CrashLogPath()];
    if (!d.length) return nil;
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (!s.length) return @"<日志存在但非文本>";
    if (s.length > maxChars) s = [s substringFromIndex:s.length - maxChars];
    return s;
}

static BOOL CrashGuard(void) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    double last = [u doubleForKey:@"ttv_last_ts"];
    BOOL ok = [u boolForKey:@"ttv_last_ok"];
    double now = CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970;

    BOOL suspect = (last > 0) && ((now - last) < 45.0) && !ok;

    [u setDouble:now forKey:@"ttv_last_ts"];
    [u setBool:NO forKey:@"ttv_last_ok"];
    [u synchronize];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        [d setBool:YES forKey:@"ttv_last_ok"];
        [d synchronize];
    });
    return suspect;
}

#pragma mark - 纯 C 类型编码解析
//
//  以前用 NSMethodSignature，它对 Swift 方法会走进 Swift 运行时（就是本次崩溃）。
//  这里只读 method_getTypeEncoding 的字符串，纯 C 处理，绝不进入 Swift。

static const char *SkipEncType(const char *p) {
    if (!p || !*p) return p;
    while (*p && strchr("rnNoORVA", *p)) p++;          // 限定符
    if (!*p) return p;
    switch (*p) {
        case '^':
            return SkipEncType(p + 1);
        case '@': {
            p++;
            if (*p == '?') { p++; break; }             // block
            if (*p == '"') { p++; while (*p && *p != '"') p++; if (*p) p++; }
            break;
        }
        case '{': case '(': case '[': {
            char open = *p;
            char close = (open == '{') ? '}' : (open == '(') ? ')' : ']';
            int depth = 0;
            while (*p) {
                if (*p == open) depth++;
                else if (*p == close) { depth--; if (depth <= 0) { p++; break; } }
                p++;
            }
            break;
        }
        case 'b': {
            p++;
            while (*p && (*p == '\'' || (*p >= '0' && *p <= '9'))) p++;
            break;
        }
        default:
            p++;
            break;
    }
    return p;
}

static void SkipEncOffset(const char **pp) {
    const char *p = *pp;
    while (*p == '-' || *p == '+' || (*p >= '0' && *p <= '9')) p++;
    *pp = p;
}

/// 返回 NO 表示"不能安全 hook"，并给出原因码
/// 原因：1 无编码 / 2 返回非 void / 3 参数非对象 / 4 参数超 4 个
static BOOL AnalyzeMethod(Method m, int *outN, BOOL *outHasBlock, int *outReason) {
    *outN = 0; *outHasBlock = NO; *outReason = 0;
    const char *enc = method_getTypeEncoding(m);
    if (!enc || !*enc) { *outReason = 1; return NO; }

    const char *p = enc;
    while (*p && strchr("rnNoORVA", *p)) p++;
    char retChar = *p;
    if (retChar != 'v') { *outReason = 2; return NO; }

    p = SkipEncType(p);
    SkipEncOffset(&p);                                  // 返回值帧大小

    int argc = 0;
    while (*p) {
        const char *t = p;
        while (*t && strchr("rnNoORVA", *t)) t++;
        if (!*t) break;
        char c = *t;

        if (argc >= 2) {                                // 跳过 self / _cmd
            if (c != '@') { *outReason = 3; return NO; }
            if (*(t + 1) == '?') *outHasBlock = YES;
        }
        p = SkipEncType(p);
        SkipEncOffset(&p);
        argc++;
        if (argc > 12) { *outReason = 3; return NO; }    // 编码异常，放弃
    }

    int n = argc >= 2 ? argc - 2 : 0;
    if (n > 4) { *outReason = 4; return NO; }
    *outN = n;
    return YES;
}

#pragma mark - hook 引擎

static NSMutableSet *gSeenMethods;
static NSUInteger gAdCand, gRevCand, gAdHook, gRevHook, gClassScanned, gClassTotal, gSwiftSkipped;

static void HookOne(Class cls, SEL sel, BOOL isMeta, TTFeature feat, BOOL canBlock,
                    NSUInteger *skipCounter, NSUInteger *okCounter) {
    Method m = isMeta ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
    if (!m) { (*skipCounter)++; return; }
    if (!gSeenMethods) gSeenMethods = [NSMutableSet set];
    NSValue *key = [NSValue valueWithPointer:(const void *)m];
    @synchronized (gSeenMethods) {
        if ([gSeenMethods containsObject:key]) return;
        [gSeenMethods addObject:key];
    }

    int n = 0; BOOL hasBlock = NO; int reason = 0;
    if (!AnalyzeMethod(m, &n, &hasBlock, &reason)) { (*skipCounter)++; return; }

    BOOL canCut = canBlock && !hasBlock;
    IMP orig = method_getImplementation(m);
    const char *cn_c = class_getName(cls);
    const char *sn_c = sel_getName(sel);
    NSString *cn = cn_c ? [NSString stringWithUTF8String:cn_c] : @"?";
    NSString *sn = sn_c ? [NSString stringWithUTF8String:sn_c] : @"?";
    char sigChar = isMeta ? '+' : '-';

    switch (n) {
        case 0: {
            method_setImplementation(m, imp_implementationWithBlock(^(id s) {
                gHits[feat]++;
                BOOL cut = canCut && FeatureEnabled(feat);
                TLog(feat, @"%@ %c[%@ %@]", cut ? @"拦截" : @"命中", sigChar, cn, sn);
                if (!cut) @try { ((void (*)(id, SEL))orig)(s, sel); } @catch (NSException *e) {}
            }));
            break;
        }
        case 1: {
            method_setImplementation(m, imp_implementationWithBlock(^(id s, id a1) {
                gHits[feat]++;
                BOOL cut = canCut && FeatureEnabled(feat);
                TLog(feat, @"%@ %c[%@ %@] arg=%@", cut ? @"拦截" : @"命中", sigChar, cn, sn,
                     [a1 isKindOfClass:[NSString class]] ? a1 : NSStringFromClass([a1 class]));
                if (!cut) @try { ((void (*)(id, SEL, id))orig)(s, sel, a1); } @catch (NSException *e) {}
            }));
            break;
        }
        case 2: {
            method_setImplementation(m, imp_implementationWithBlock(^(id s, id a1, id a2) {
                gHits[feat]++;
                BOOL cut = canCut && FeatureEnabled(feat);
                TLog(feat, @"%@ %c[%@ %@]", cut ? @"拦截" : @"命中", sigChar, cn, sn);
                if (!cut) @try { ((void (*)(id, SEL, id, id))orig)(s, sel, a1, a2); } @catch (NSException *e) {}
            }));
            break;
        }
        case 3: {
            method_setImplementation(m, imp_implementationWithBlock(^(id s, id a1, id a2, id a3) {
                gHits[feat]++;
                BOOL cut = canCut && FeatureEnabled(feat);
                TLog(feat, @"%@ %c[%@ %@]", cut ? @"拦截" : @"命中", sigChar, cn, sn);
                if (!cut) @try { ((void (*)(id, SEL, id, id, id))orig)(s, sel, a1, a2, a3); } @catch (NSException *e) {}
            }));
            break;
        }
        default: {
            method_setImplementation(m, imp_implementationWithBlock(^(id s, id a1, id a2, id a3, id a4) {
                gHits[feat]++;
                BOOL cut = canCut && FeatureEnabled(feat);
                TLog(feat, @"%@ %c[%@ %@]", cut ? @"拦截" : @"命中", sigChar, cn, sn);
                if (!cut) @try { ((void (*)(id, SEL, id, id, id, id))orig)(s, sel, a1, a2, a3, a4); } @catch (NSException *e) {}
            }));
            break;
        }
    }
    (*okCounter)++;
}

static BOOL SkipClassPrefix(const char *cn) {
    static const char *prefixes[] = {"NS", "UI", "CA", "CF", "__", "Swift", "_", "WK", "AV", "SF",
                                     "Core", "Web", "MTL", "GL", "OS_", "Tt", "GT", "RP", "MN"};
    for (size_t i = 0; i < sizeof(prefixes) / sizeof(prefixes[0]); i++) {
        size_t L = strlen(prefixes[i]);
        if (strncmp(cn, prefixes[i], L) == 0) return YES;
    }
    return NO;
}

static BOOL ClassHintOK(const char *cn, BOOL forAd) {
    static const char *adHints[] = {"Splash", "Launch", "Ad", "GDT", "BU", "KS", "CSJ",
                                    "ToBid", "Sigmob", "Pangle", "Mintegral", "Baidu",
                                    "Mob", "Opening", "Oct"};
    static const char *revHints[] = {"Message", "Msg", "Chat", "IM", "Conversation", "Session",
                                     "Notify", "Revoke", "Recall", "Group", "Room", "Gift"};
    if (forAd) {
        for (size_t i = 0; i < sizeof(adHints) / sizeof(adHints[0]); i++)
            if (strcasestr(cn, adHints[i])) return YES;
    } else {
        for (size_t i = 0; i < sizeof(revHints) / sizeof(revHints[0]); i++)
            if (strcasestr(cn, revHints[i])) return YES;
    }
    return NO;
}

static void ScanAndHook(void) {
    if (gScanRunning) return;
    gScanRunning = YES;
    @autoreleasepool {
        int total = objc_getClassList(NULL, 0);
        if (total <= 0) { gScanRunning = NO; return; }
        Class *list = (Class *)malloc(sizeof(Class) * (size_t)(total + 1));
        if (!list) { gScanRunning = NO; return; }
        total = objc_getClassList(list, total);
        gClassTotal = (NSUInteger)total;

        NSUInteger adSkip = 0, revSkip = 0, hintHit = 0;
        gAdCand = gRevCand = 0;
        gSwiftSkipped = 0;

        for (int i = 0; i < total; i++) {
            @autoreleasepool {
                @try {
                    Class c = list[i];
                    if (!c) continue;
                    const char *cn = class_getName(c);
                    if (!cn || !*cn) continue;

                    // 关键修复 1：Swift 类一律不碰（类名形如 Module.Class）
                    if (strchr(cn, '.')) { gSwiftSkipped++; continue; }
                    if (SkipClassPrefix(cn)) continue;

                    BOOL adOK  = ClassHintOK(cn, YES);
                    BOOL revOK = ClassHintOK(cn, NO);
                    if (!adOK && !revOK) continue;
                    hintHit++;

                    for (int meta = 0; meta < 2; meta++) {
                        Class target = meta ? object_getClass(c) : c;
                        if (meta && !object_isClass(target)) continue;
                        unsigned int mc = 0;
                        Method *ms = class_copyMethodList(target, &mc);
                        if (!ms) continue;
                        for (unsigned int j = 0; j < mc; j++) {
                            const char *nm = sel_getName(method_getName(ms[j]));
                            if (!nm) continue;

                            if (adOK && (strstr(nm, "splash") || strstr(nm, "Splash"))) {
                                gAdCand++;
                                BOOL cutOK = (strncmp(nm, "show", 4) == 0) ||
                                             (strncmp(nm, "present", 7) == 0) ||
                                             (strncmp(nm, "display", 7) == 0);
                                HookOne(c, method_getName(ms[j]), meta ? YES : NO, FAd, cutOK,
                                        &adSkip, &gAdHook);
                            } else if (revOK && (strstr(nm, "evoke") || strstr(nm, "ecall") ||
                                                 strstr(nm, "Revoke") || strstr(nm, "Recall"))) {
                                gRevCand++;
                                HookOne(c, method_getName(ms[j]), meta ? YES : NO, FRevoke, NO,
                                        &revSkip, &gRevHook);
                            }
                        }
                        free(ms);
                        gClassScanned++;
                    }
                } @catch (NSException *e) {
                    TLog(FScan, @"类处理异常 %@", e.reason);
                }
            }
        }
        free(list);
        gSkips[FAd] = adSkip;
        gSkips[FRevoke] = revSkip;

        TLog(FScan, @"扫描完成：总类 %lu · 跳过 Swift 类 %lu · 类名命中 %lu · 检查 %lu",
             (unsigned long)gClassTotal, (unsigned long)gSwiftSkipped,
             (unsigned long)hintHit, (unsigned long)gClassScanned);
        TLog(FScan, @"广告候选 %lu（装上 %lu / 跳过 %lu）· 撤回候选 %lu（装上 %lu / 跳过 %lu）",
             (unsigned long)gAdCand, (unsigned long)gAdHook, (unsigned long)adSkip,
             (unsigned long)gRevCand, (unsigned long)gRevHook, (unsigned long)revSkip);
        TLog(FScan, @"开关：去广告 %@ · 防撤回 %@",
             FeatureEnabled(FAd) ? @"开" : @"关", FeatureEnabled(FRevoke) ? @"开" : @"关");
    }
    gScanRunning = NO;
}

#pragma mark - 版本伪装

static NSString *const kFakeShort = @"6.90.0";
static NSString *const kFakeBuild = @"5302557";
static NSString *gRealShort = @"?";
static NSString *gRealBuild = @"?";

static id (*gOrigOIK)(id, SEL, NSString *);
static id SpoofOIK(id self, SEL _cmd, NSString *key) {
    id v = gOrigOIK ? gOrigOIK(self, _cmd, key) : nil;
    if (FeatOn(kSpoofKey, NO) && self == [NSBundle mainBundle] && [key isKindOfClass:[NSString class]]) {
        if ([key isEqualToString:@"CFBundleShortVersionString"]) return kFakeShort;
        if ([key isEqualToString:@"CFBundleVersion"])            return kFakeBuild;
    }
    return v;
}

static void InstallSpoof(void) {
    Class NB = [NSBundle class];
    Method m1 = class_getInstanceMethod(NB, @selector(objectForInfoDictionaryKey:));
    if (m1) {
        gOrigOIK = (void *)method_getImplementation(m1);
        method_setImplementation(m1, (IMP)SpoofOIK);
    }
    id rs = gOrigOIK ? gOrigOIK([NSBundle mainBundle], @selector(objectForInfoDictionaryKey:),
                                @"CFBundleShortVersionString") : nil;
    id rb = gOrigOIK ? gOrigOIK([NSBundle mainBundle], @selector(objectForInfoDictionaryKey:),
                                @"CFBundleVersion") : nil;
    if ([rs isKindOfClass:[NSString class]]) gRealShort = [rs copy];
    if ([rb isKindOfClass:[NSString class]]) gRealBuild = [rb copy];
    TLog(FSpoof, @"真实版本 %@(%@) · 伪装 %@", gRealShort, gRealBuild,
         FeatOn(kSpoofKey, NO) ? @"开" : @"关");
}

#pragma mark - 报告

static NSString *FeatureReport(TTFeature f, NSUInteger show) {
    NSMutableString *s = [NSMutableString string];
    NSArray *logs = FCopyLogs(f);
    NSString *state = @"开";
    if (f == FAd)     state = FeatureEnabled(FAd) ? @"开（拦截）" : @"关";
    if (f == FRevoke) state = FeatureEnabled(FRevoke) ? @"开（只记录）" : @"关";
    if (f == FSpoof)  state = FeatOn(kSpoofKey, NO) ? @"开" : @"关";
    [s appendFormat:@"【%@】%@ · 命中 %lu · 跳过 %lu · 日志 %lu 条\n",
        FName(f), state,
        (unsigned long)gHits[f], (unsigned long)gSkips[f], (unsigned long)logs.count];
    NSUInteger from = logs.count > show ? logs.count - show : 0;
    if (!logs.count) [s appendString:@"  (还没有日志)\n"];
    for (NSUInteger i = from; i < logs.count; i++) [s appendFormat:@"  %@\n", logs[i]];
    [s appendString:@"\n"];
    return s;
}

static NSString *CrashSection(void) {
    NSMutableString *s = [NSMutableString string];
    [s appendString:@"【崩溃记录 · ttv_crash.log】\n"];
    NSString *c = ReadCrashTail(2400);
    if (!c.length) [s appendString:@"  (没有崩溃记录)\n"];
    else [s appendFormat:@"%@\n", c];
    [s appendString:@"\n"];
    return s;
}

static NSString *FullReport(void) {
    NSMutableString *s = [NSMutableString string];
    [s appendString:@"TT 增强 v12 · 两级面板\n"];
    [s appendFormat:@"宿主 %@ %@(%@)\n", [[NSBundle mainBundle] bundleIdentifier],
        gRealShort, gRealBuild];
    if (gSafeMode) [s appendString:@"安全模式：上次疑似闪退，本次未自动扫描\n"];
    [s appendString:@"\n"];
    [s appendString:CrashSection()];
    [s appendString:FeatureReport(FCore, 20)];
    [s appendString:FeatureReport(FScan, 14)];
    [s appendString:FeatureReport(FAd, 20)];
    [s appendString:FeatureReport(FRevoke, 20)];
    [s appendString:FeatureReport(FSpoof, 6)];
    [s appendString:@"【怎么看】\n"];
    [s appendString:@"  · 崩溃段：栈里出现 libTTCoreSupport 就是本模块，出现 TT 就是 App 自身\n"];
    [s appendString:@"  · 扫描段：装上 0 且跳过很多 = 类型编码不符合安全条件，看跳过数\n"];
    [s appendString:@"  · 去广告：命中=调用未拦；拦截=已掐掉\n"];
    [s appendString:@"  · 防撤回：只记录入口，用于定位真实撤回方法\n"];
    return s;
}

#pragma mark - 面板（两级：功能 / 日志）

static UIColor *BrandBlue(void) { return [UIColor colorWithRed:0.145 green:0.388 blue:0.922 alpha:1.0]; }

static UILabel *RowLabel(NSString *text, CGFloat size, UIFontWeight w, UIColor *color) {
    UILabel *l = [UILabel new];
    l.text = text;
    l.font = [UIFont systemFontOfSize:size weight:w];
    l.textColor = color ?: [UIColor labelColor];
    l.numberOfLines = 1;
    return l;
}

static UIView *Card(NSString *title, NSArray<UIView *> *rows) {
    UIView *card = [UIView new];
    card.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    card.layer.cornerRadius = 12;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.layer.shadowColor = [UIColor blackColor].CGColor;
    card.layer.shadowOpacity = 0.06;
    card.layer.shadowRadius = 8;
    card.layer.shadowOffset = CGSizeMake(0, 2);
    card.layer.masksToBounds = NO;

    UILabel *t = RowLabel(title, 11.5, UIFontWeightSemibold, [UIColor secondaryLabelColor]);

    UIStackView *inner = [[UIStackView alloc] initWithArrangedSubviews:rows];
    inner.axis = UILayoutConstraintAxisVertical;
    inner.spacing = 0;

    UIStackView *outer = [[UIStackView alloc] initWithArrangedSubviews:@[t, inner]];
    outer.axis = UILayoutConstraintAxisVertical;
    outer.spacing = 8;
    outer.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:outer];
    [NSLayoutConstraint activateConstraints:@[
        [outer.topAnchor constraintEqualToAnchor:card.topAnchor constant:12],
        [outer.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [outer.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
        [outer.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12],
    ]];
    return card;
}

static UIView *SwitchRow(NSString *title, NSString *sub, BOOL on, id target, SEL act) {
    UIView *row = [UIView new];
    UILabel *l = RowLabel(title, 15, UIFontWeightRegular, [UIColor labelColor]);
    l.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:l];

    UISwitch *sw = [UISwitch new];
    sw.on = on;
    sw.onTintColor = BrandBlue();
    sw.translatesAutoresizingMaskIntoConstraints = NO;
    [sw addTarget:target action:act forControlEvents:UIControlEventValueChanged];
    [row addSubview:sw];

    NSMutableArray *cs = [NSMutableArray array];
    [cs addObjectsFromArray:@[
        [sw.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [sw.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [l.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [l.trailingAnchor constraintLessThanOrEqualToAnchor:sw.leadingAnchor constant:-8],
    ]];
    if (sub.length) {
        UILabel *s = RowLabel(sub, 11.5, UIFontWeightRegular, [UIColor secondaryLabelColor]);
        s.translatesAutoresizingMaskIntoConstraints = NO;
        [row addSubview:s];
        [cs addObjectsFromArray:@[
            [l.topAnchor constraintEqualToAnchor:row.topAnchor constant:9],
            [s.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
            [s.topAnchor constraintEqualToAnchor:l.bottomAnchor constant:1],
            [s.trailingAnchor constraintLessThanOrEqualToAnchor:sw.leadingAnchor constant:-8],
            [row.heightAnchor constraintEqualToConstant:58],
        ]];
    } else {
        [cs addObjectsFromArray:@[
            [l.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [row.heightAnchor constraintEqualToConstant:44],
        ]];
    }
    [NSLayoutConstraint activateConstraints:cs];
    return row;
}

static UIView *ButtonRow(NSString *title, id target, SEL act) {
    UIView *row = [UIView new];
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:15];
    [b setTitleColor:BrandBlue() forState:UIControlStateNormal];
    b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b addTarget:target action:act forControlEvents:UIControlEventTouchUpInside];
    [row addSubview:b];
    [NSLayoutConstraint activateConstraints:@[
        [b.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [b.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [b.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [row.heightAnchor constraintEqualToConstant:44],
    ]];
    return row;
}

@interface TTSPanelVC : UIViewController
@end

@implementation TTSPanelVC {
    UISegmentedControl *_seg;      // 一级：功能 / 日志
    UISegmentedControl *_logSeg;   // 二级（日志页内）：全部/核心/扫描/广告/撤回/崩溃
    UIView *_pageFunc;
    UIView *_pageLog;
    UITextView *_tv;
    UILabel *_stat;
    NSInteger _logFilter;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"TT 增强";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.navigationController.navigationBar.tintColor = BrandBlue();

    _seg = [[UISegmentedControl alloc] initWithItems:@[@"功能", @"日志"]];
    _seg.selectedSegmentIndex = 0;
    [_seg addTarget:self action:@selector(onSeg:) forControlEvents:UIControlEventValueChanged];
    _seg.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_seg];

    _pageFunc = [self buildFuncPage];
    _pageLog  = [self buildLogPage];
    [self.view addSubview:_pageFunc];
    [self.view addSubview:_pageLog];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_seg.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [_seg.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [_seg.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [_seg.heightAnchor constraintEqualToConstant:32],

        [_pageFunc.topAnchor constraintEqualToAnchor:_seg.bottomAnchor constant:8],
        [_pageFunc.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [_pageFunc.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [_pageFunc.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],

        [_pageLog.topAnchor constraintEqualToAnchor:_seg.bottomAnchor constant:8],
        [_pageLog.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [_pageLog.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [_pageLog.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
    ]];
    _pageLog.hidden = YES;

    UIBarButtonItem *close = [[UIBarButtonItem alloc] initWithTitle:@"关闭"
                                                             style:UIBarButtonItemStyleDone
                                                            target:self action:@selector(onClose)];
    UIBarButtonItem *copy  = [[UIBarButtonItem alloc] initWithTitle:@"复制"
                                                             style:UIBarButtonItemStylePlain
                                                            target:self action:@selector(onCopy)];
    self.navigationItem.leftBarButtonItem = close;
    self.navigationItem.rightBarButtonItems = @[copy,
        [[UIBarButtonItem alloc] initWithTitle:@"刷新" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(onRefresh)]];
}

- (UIView *)buildFuncPage {
    UIScrollView *sv = [UIScrollView new];
    sv.alwaysBounceVertical = YES;
    sv.translatesAutoresizingMaskIntoConstraints = NO;

    UIView *featCard = Card(@"增强功能", @[
        SwitchRow(@"去广告", @"拦掉开屏/插屏的展示调用", FeatureEnabled(FAd),
                  self, @selector(onAd:)),
        SwitchRow(@"防撤回", @"当前只记录入口，不拦截（实验中）", FeatureEnabled(FRevoke),
                  self, @selector(onRev:)),
        SwitchRow(@"版本伪装", @"把 Bundle 版本号改成目标值", FeatOn(kSpoofKey, NO),
                  self, @selector(onSpoof:)),
    ]);
    UIView *opsCard = Card(@"维护", @[
        ButtonRow(@"重新扫描全部类（会重建 hook）", self, @selector(onRescan)),
        ButtonRow(@"清空崩溃日志", self, @selector(onClearCrash)),
        ButtonRow(@"复制完整日志", self, @selector(onCopy)),
    ]);

    _stat = RowLabel(@"", 11.5, UIFontWeightRegular, [UIColor secondaryLabelColor]);
    _stat.numberOfLines = 0;
    UIView *statCard = Card(@"状态", @[_stat]);

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[featCard, opsCard, statCard]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [sv addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:sv.topAnchor constant:12],
        [stack.leadingAnchor constraintEqualToAnchor:sv.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:sv.trailingAnchor constant:-16],
        [stack.bottomAnchor constraintEqualToAnchor:sv.bottomAnchor constant:-24],
        [stack.widthAnchor constraintEqualToAnchor:sv.widthAnchor constant:-32],
    ]];
    return sv;
}

- (UIView *)buildLogPage {
    UIView *v = [UIView new];
    v.translatesAutoresizingMaskIntoConstraints = NO;

    _logSeg = [[UISegmentedControl alloc] initWithItems:@[@"全部", @"核心", @"扫描", @"广告", @"撤回", @"崩溃"]];
    _logSeg.selectedSegmentIndex = 0;
    _logSeg.translatesAutoresizingMaskIntoConstraints = NO;
    [_logSeg addTarget:self action:@selector(onLogSeg:) forControlEvents:UIControlEventValueChanged];
    [v addSubview:_logSeg];

    _tv = [UITextView new];
    _tv.editable = NO;
    _tv.selectable = YES;
    _tv.alwaysBounceVertical = YES;
    _tv.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular];
    _tv.textContainerInset = UIEdgeInsetsMake(10, 10, 10, 10);
    _tv.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    _tv.layer.cornerRadius = 12;
    _tv.layer.cornerCurve = kCACornerCurveContinuous;
    _tv.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:_tv];

    [NSLayoutConstraint activateConstraints:@[
        [_logSeg.topAnchor constraintEqualToAnchor:v.topAnchor constant:4],
        [_logSeg.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:16],
        [_logSeg.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-16],
        [_logSeg.heightAnchor constraintEqualToConstant:30],

        [_tv.topAnchor constraintEqualToAnchor:_logSeg.bottomAnchor constant:8],
        [_tv.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:16],
        [_tv.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-16],
        [_tv.bottomAnchor constraintEqualToAnchor:v.bottomAnchor constant:-12],
    ]];
    return v;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self onRefresh];
}

- (void)onSeg:(UISegmentedControl *)s {
    BOOL funcPage = (s.selectedSegmentIndex == 0);
    _pageFunc.hidden = !funcPage;
    _pageLog.hidden = funcPage;
    if (!funcPage) [self refreshLogText];
}

- (void)onLogSeg:(UISegmentedControl *)s {
    _logFilter = s.selectedSegmentIndex;
    [self refreshLogText];
}

- (void)refreshLogText {
    NSString *t = nil;
    switch (_logFilter) {
        case 0: t = FullReport(); break;
        case 1: t = FeatureReport(FCore, 60); break;
        case 2: t = FeatureReport(FScan, 40); break;
        case 3: t = FeatureReport(FAd, 50); break;
        case 4: t = FeatureReport(FRevoke, 50); break;
        default: t = CrashSection(); break;
    }
    _tv.text = t ?: @"";
    _tv.contentOffset = CGPointZero;
}

- (void)onRefresh {
    [self refreshLogText];
    if (_stat) {
        _stat.text = [NSString stringWithFormat:
            @"总类 %lu · 跳过 Swift %lu · 已检查 %lu\n广告 hook %lu/%lu · 撤回 hook %lu/%lu\n拦截状态：去广告 %@ · 防撤回 %@",
            (unsigned long)gClassTotal, (unsigned long)gSwiftSkipped, (unsigned long)gClassScanned,
            (unsigned long)gAdHook, (unsigned long)gAdCand,
            (unsigned long)gRevHook, (unsigned long)gRevCand,
            FeatureEnabled(FAd) ? @"开" : @"关",
            FeatureEnabled(FRevoke) ? @"开" : @"关"];
    }
}

- (void)onAd:(UISwitch *)s {
    FeatSet(kAdKey, s.isOn);
    TLog(FCore, @"去广告被切到 %@", s.isOn ? @"开" : @"关");
    [self onRefresh];
}

- (void)onRev:(UISwitch *)s {
    FeatSet(kRevKey, s.isOn);
    TLog(FCore, @"防撤回被切到 %@（本版仍只记录）", s.isOn ? @"开" : @"关");
    [self onRefresh];
}

- (void)onSpoof:(UISwitch *)s {
    FeatSet(kSpoofKey, s.isOn);
    TLog(FCore, @"版本伪装被切到 %@", s.isOn ? @"开" : @"关");
    [self onRefresh];
}

- (void)onRescan {
    FeatSet(kScanOff, NO);
    gSafeMode = NO;
    gAdHook = gRevHook = 0;
    if (gSeenMethods) [gSeenMethods removeAllObjects];
    TLog(FScan, @"手动重新扫描…");
    [self onRefresh];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        ScanAndHook();
        dispatch_async(dispatch_get_main_queue(), ^{ [self onRefresh]; });
    });
}

- (void)onClearCrash {
    [[NSFileManager defaultManager] removeItemAtPath:CrashLogPath() error:NULL];
    gCrashFd = open(CrashLogPathC(), O_WRONLY | O_CREAT | O_APPEND, 0644);
    TLog(FCore, @"崩溃日志已清空");
    [self onRefresh];
}

- (void)onCopy {
    [UIPasteboard generalPasteboard].string = FullReport();
    TLog(FCore, @"完整日志已复制到剪贴板");
}

- (void)onClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

static UIWindow *TopWindow(void) {
    UIWindow *best = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (!w.isHidden && w.alpha > 0.01) best = w;
    }
    return best ?: [UIApplication sharedApplication].keyWindow;
}

@interface TTSPanelHook : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)shared;
- (void)attach;
@end

@implementation TTSPanelHook

+ (instancetype)shared {
    static TTSPanelHook *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [self new]; });
    return s;
}

- (void)attach {
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.isHidden) continue;
        BOOL has = NO;
        for (UIGestureRecognizer *g in w.gestureRecognizers) {
            if ([g isKindOfClass:[UILongPressGestureRecognizer class]] &&
                ((UILongPressGestureRecognizer *)g).numberOfTouchesRequired == 1) { has = YES; break; }
        }
        if (has) continue;
        UILongPressGestureRecognizer *lp =
            [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLongPress:)];
        lp.minimumPressDuration = 0.8;
        lp.numberOfTouchesRequired = 1;
        lp.cancelsTouchesInView = NO;
        lp.delegate = self;
        [w addGestureRecognizer:lp];
        TLog(FCore, @"面板手势已挂在窗口 %@", NSStringFromClass([w class]));
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
        shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    @try {
        UIViewController *root = TopWindow().rootViewController;
        while (root.presentedViewController) root = root.presentedViewController;
        if (!root) { TLog(FCore, @"面板打开失败：没有 rootViewController"); return; }
        UINavigationController *nav =
            [[UINavigationController alloc] initWithRootViewController:[TTSPanelVC new]];
        nav.modalPresentationStyle = UIModalPresentationPageSheet;
        [root presentViewController:nav animated:YES completion:nil];
        TLog(FCore, @"面板已打开");
    } @catch (NSException *e) {
        TLog(FCore, @"面板打开异常 %@", e.reason);
    }
}

@end

#pragma mark - 入口

__attribute__((constructor)) static void TTVInit(void) {
    @autoreleasepool {
        gT0 = CFAbsoluteTimeGetCurrent();
        InstallCrashCatcher();

        // 版本升级：清掉上一次自愈留下的「停扫描」标记，让新版本正常跑一次
        NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
        NSInteger build = [u integerForKey:kBuildKey];
        if (build != kBuildNo) {
            [u setInteger:kBuildNo forKey:kBuildKey];
            [u setBool:NO forKey:kScanOff];
            [u synchronize];
        }

        Dl_info info;
        NSString *selfPath = @"?";
        if (dladdr((const void *)&TTVInit, &info) && info.dli_fname) {
            selfPath = [NSString stringWithUTF8String:info.dli_fname];
        }
        TLog(FCore, @"模块已加载 v12：%@", selfPath);
        TLog(FCore, @"宿主 %@ %@(%@)，系统 %@",
             [[NSBundle mainBundle] bundleIdentifier],
             [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"],
             [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"],
             [UIDevice currentDevice].systemVersion);
        TLog(FCore, @"开关：去广告 %@ · 防撤回 %@ · 伪装 %@ · 崩溃日志 %@",
             FeatureEnabled(FAd) ? @"开" : @"关",
             FeatureEnabled(FRevoke) ? @"开" : @"关",
             FeatOn(kSpoofKey, NO) ? @"开" : @"关",
             CrashLogPath());

        @try { InstallSpoof(); } @catch (NSException *e) { TLog(FSpoof, @"安装异常 %@", e.reason); }

        BOOL suspect = CrashGuard();
        if (suspect) {
            gSafeMode = YES;
            FeatSet(kScanOff, YES);
            TLog(FCore, @"上次 25 秒内异常退出，本次安全模式：不自动扫描");
            TLog(FCore, @"去「功能 - 重新扫描」手动再试；崩溃原因见「日志 - 崩溃」");
        } else if (FeatOn(kScanOff, NO)) {
            gSafeMode = YES;
            TLog(FCore, @"扫描被上次的自愈关闭，去「功能 - 重新扫描」重新开启");
        } else {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                           dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                @try { ScanAndHook(); } @catch (NSException *e) { TLog(FScan, @"扫描异常 %@", e.reason); }
            });
        }

        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            for (NSNumber *d in @[@2.0, @4.0, @9.0]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                   (int64_t)(d.doubleValue * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    @try { [[TTSPanelHook shared] attach]; } @catch (NSException *e) {}
                });
            }
        }];

        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            @try { [[TTSPanelHook shared] attach]; } @catch (NSException *e) {}
        }];
    }
}
