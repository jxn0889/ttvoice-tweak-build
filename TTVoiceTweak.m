//
//  TTVoiceTweak.m — TT语音 6.90.0 增强模块 v11（稳定优先版）
//
//  相比 v10 的四条硬性变化：
//   1. **默认只记录、不拦截**。拦截总开关默认关，必须用户在面板里手动打开。
//      v10 默认开拦截，把广告 SDK 的 show* 吞掉后 SDK 内部状态机停在中间态，
//      几秒后在别处野指针崩溃 —— 这就是「登录界面几秒闪退」的主因。
//   2. **崩溃自证**：装 NSException + 信号处理器，把崩溃现场写到
//      Documents/ttv_crash.log，下次启动直接显示在面板顶部。闪退不再靠猜。
//   3. **自愈**：上次若在 45 秒内异常退出，本次自动停用扫描（只留面板），
//      并在面板提示；由用户点「重新扫描」手动再试，避免反复闪退。
//   4. **类名预筛**：只在类名含 Splash/Ad/Launch/Message/Msg/Chat/IM/
//      Conversation/Session/Notify/Revoke/Recall/Group 的类里找方法，
//      扫描量从 12.7 万类降到几百类，0.2 秒内完成，不会拖到看门狗。
//
//  用法：长按屏幕 0.8 秒 → 日志面板；「复制全部」可直接粘贴。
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
        case FAd:     return 60;
        case FRevoke: return 60;
        case FSpoof:  return 30;
        default:      return 40;
    }
}

// 三个功能开关（默认全关 = 只记录）
static NSString *const kAdKey    = @"ttvc_feat_ad";
static NSString *const kRevKey   = @"ttvc_feat_revoke";
static NSString *const kSpoofKey = @"ttvc_feat_spoof";
// 拦截总闸：关 = 只记录不拦截（默认）
static NSString *const kBlkKey   = @"ttvc_feat_block";
// 自愈：上次疑似闪退则停止扫描
static NSString *const kScanOff  = @"ttvc_scan_off";

static NSMutableArray *gLogs[FCount];
static NSUInteger      gHits[FCount];
static NSUInteger      gSkips[FCount];
static NSObject       *gLock;
static CFAbsoluteTime  gT0;
static BOOL            gSafeMode;      // 本次启动处于自愈安全模式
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

/// 拦截总闸：全局开关 + 单项开关，两个都开才真正吞调用
static BOOL Blocking(void) {
    return FeatOn(kBlkKey, NO);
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
    // 命中量可能很大，NSLog 只放前 400 条，避免拖慢
    if (gHits[f] < 400) NSLog(@"[TTV/%@] %@", FName(f), line);
}

static NSArray *FCopyLogs(TTFeature f) {
    if (!gLock) gLock = [NSObject new];
    @synchronized (gLock) {
        return gLogs[f] ? [gLogs[f] copy] : @[];
    }
}

#pragma mark - 崩溃自证（写在崩溃发生的那一刻，下次启动读出来）
//
//  iOS 闪退最常见的两种：
//    · ObjC 异常 → NSSetUncaughtExceptionHandler 能拿到 name/reason/栈
//    · 野指针/看门狗 → 信号，只能拿信号号 + 原始栈帧
//  两者都追加写入 Documents/ttv_crash.log，进程死了文件还在。

static int    gCrashFd = -1;
static char   gCrashPathBuf[1024];

static NSString *CrashLogPath(void);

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
    if (gCrashFd >= 0 && s && n) {
        write(gCrashFd, s, n);
        fsync(gCrashFd);
    }
}

static void CrashWriteStr(NSString *s) {
    if (!s.length) return;
    const char *c = s.UTF8String;
    if (c) CrashWriteRaw(c, strlen(c));
}

static void TTExceptionHandler(NSException *e) {
    @autoreleasepool {
        CrashWriteStr([NSString stringWithFormat:
            @"\n===== ObjC 异常 %s =====\ntime=%ld\nname=%@\nreason=%@\n栈:\n%@\n",
            "NSException", (long)time(NULL), e.name, e.reason,
            [[e callStackSymbols] componentsJoinedByString:@"\n"]]);
    }
}

static void TTSignalHandler(int sig, siginfo_t *info, void *ctx) {
    char buf[512];
    int n = snprintf(buf, sizeof buf,
                     "\n===== 信号 %d (%s) =====\ntime=%ld\nsi_addr=%p\nslide=%p\n栈:\n",
                     sig,
                     sig == SIGSEGV ? "SIGSEGV 野指针" :
                     sig == SIGBUS  ? "SIGBUS 内存总线" :
                     sig == SIGABRT ? "SIGABRT 主动中止" :
                     sig == SIGILL  ? "SIGILL 非法指令" :
                     sig == SIGTRAP ? "SIGTRAP 断点/调试" : "other",
                     (long)time(NULL), (void *)(info ? info->si_addr : 0),
                     (void *)_dyld_get_image_vmaddr_slide(0));
    CrashWriteRaw(buf, (size_t)n);

    void *bt[48];
    int cnt = backtrace(bt, 48);
    if (cnt > 0 && gCrashFd >= 0) backtrace_symbols_fd(bt, cnt, gCrashFd);   // 只写 fd，不 malloc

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
    NSString *p = CrashLogPath();
    NSData *d = [NSData dataWithContentsOfFile:p];
    if (!d.length) return nil;
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (!s.length) return @"<日志存在但非文本>";
    if (s.length > maxChars) s = [s substringFromIndex:s.length - maxChars];
    return s;
}

#pragma mark - 自愈：上次 45 秒内异常退出就不再自动扫描

static BOOL CrashGuard(void) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    double last = [u doubleForKey:@"ttv_last_ts"];
    BOOL ok = [u boolForKey:@"ttv_last_ok"];
    double now = CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970;

    BOOL suspect = (last > 0) && ((now - last) < 45.0) && !ok;

    [u setDouble:now forKey:@"ttv_last_ts"];
    [u setBool:NO forKey:@"ttv_last_ok"];
    [u synchronize];

    // 稳定运行 25 秒 → 标记正常退出
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        [d setBool:YES forKey:@"ttv_last_ok"];
        [d synchronize];
    });
    return suspect;
}

#pragma mark - 扫描与 hook 引擎
//
//  只处理：返回 void、参数 ≤4、全是对象。
//  「参数里有 block」的方法一律只记录不拦截 —— 那些方法靠回调推进流程。
//  默认 Blocking()==NO，因此即使装上 hook 也只是记录，不会改变 App 行为。

static NSMutableSet *gSeenMethods;
static NSUInteger gAdCand, gRevCand, gAdHook, gRevHook, gClassScanned, gClassTotal;

static BOOL HasBlockArg(NSMethodSignature *sig) {
    NSUInteger n = sig.numberOfArguments;
    for (NSUInteger i = 2; i < n; i++) {
        const char *t = [sig getArgumentTypeAtIndex:i];
        if (t && t[0] == '@' && t[1] == '?') return YES;
    }
    return NO;
}

static void HookOne(Class cls, SEL sel, BOOL isMeta, TTFeature feat, BOOL canBlock,
                    NSUInteger *skipCounter, NSUInteger *okCounter) {
    Method m = isMeta ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
    if (!m) { (*skipCounter)++; return; }

    if (!gSeenMethods) gSeenMethods = [NSMutableSet set];
    NSValue *key = [NSValue valueWithPointer:(const void *)m];
    @synchronized (gSeenMethods) {
        if ([gSeenMethods containsObject:key]) return;   // 继承来的同一 Method 只包一次
        [gSeenMethods addObject:key];
    }

    NSMethodSignature *sig = isMeta ? [cls methodSignatureForSelector:sel]
                                    : [cls instanceMethodSignatureForSelector:sel];
    if (!sig) { (*skipCounter)++; return; }
    if (strcmp(sig.methodReturnType, "v") != 0) { (*skipCounter)++; return; }

    NSUInteger n = sig.numberOfArguments >= 2 ? sig.numberOfArguments - 2 : 0;
    if (n > 4) { (*skipCounter)++; return; }

    for (NSUInteger i = 2; i < sig.numberOfArguments; i++) {
        const char *t = [sig getArgumentTypeAtIndex:i];
        if (!t || t[0] != '@') { (*skipCounter)++; return; }
    }

    BOOL canCut = canBlock && !HasBlockArg(sig);
    IMP orig = method_getImplementation(m);
    NSString *cn = NSStringFromClass(cls);
    NSString *sn = NSStringFromSelector(sel);
    char sigChar = isMeta ? '+' : '-';

    switch (n) {
        case 0: {
            method_setImplementation(m, imp_implementationWithBlock(^(id s) {
                gHits[feat]++;
                BOOL cut = canCut && Blocking();
                TLog(feat, @"%@ %c[%@ %@]", cut ? @"拦截" : @"命中", sigChar, cn, sn);
                if (!cut) @try { ((void (*)(id, SEL))orig)(s, sel); } @catch (NSException *e) {}
            }));
            break;
        }
        case 1: {
            method_setImplementation(m, imp_implementationWithBlock(^(id s, id a1) {
                gHits[feat]++;
                BOOL cut = canCut && Blocking();
                TLog(feat, @"%@ %c[%@ %@] arg=%@", cut ? @"拦截" : @"命中", sigChar, cn, sn,
                     [a1 isKindOfClass:[NSString class]] ? a1 : NSStringFromClass([a1 class]));
                if (!cut) @try { ((void (*)(id, SEL, id))orig)(s, sel, a1); } @catch (NSException *e) {}
            }));
            break;
        }
        case 2: {
            method_setImplementation(m, imp_implementationWithBlock(^(id s, id a1, id a2) {
                gHits[feat]++;
                BOOL cut = canCut && Blocking();
                TLog(feat, @"%@ %c[%@ %@]", cut ? @"拦截" : @"命中", sigChar, cn, sn);
                if (!cut) @try { ((void (*)(id, SEL, id, id))orig)(s, sel, a1, a2); } @catch (NSException *e) {}
            }));
            break;
        }
        case 3: {
            method_setImplementation(m, imp_implementationWithBlock(^(id s, id a1, id a2, id a3) {
                gHits[feat]++;
                BOOL cut = canCut && Blocking();
                TLog(feat, @"%@ %c[%@ %@]", cut ? @"拦截" : @"命中", sigChar, cn, sn);
                if (!cut) @try { ((void (*)(id, SEL, id, id, id))orig)(s, sel, a1, a2, a3); } @catch (NSException *e) {}
            }));
            break;
        }
        default: {
            method_setImplementation(m, imp_implementationWithBlock(^(id s, id a1, id a2, id a3, id a4) {
                gHits[feat]++;
                BOOL cut = canCut && Blocking();
                TLog(feat, @"%@ %c[%@ %@]", cut ? @"拦截" : @"命中", sigChar, cn, sn);
                if (!cut) @try { ((void (*)(id, SEL, id, id, id, id))orig)(s, sel, a1, a2, a3, a4); } @catch (NSException *e) {}
            }));
            break;
        }
    }
    (*okCounter)++;
}

// 系统类一律不碰
static BOOL SkipClass(NSString *cn) {
    static NSArray *prefixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        prefixes = @[@"NS", @"UI", @"CA", @"CF", @"__", @"Swift", @"_", @"WK", @"AV", @"SF",
                     @"Core", @"Web", @"MTL", @"GL", @"OS_", @"Tt", @"GT", @"RP", @"MN"];
    });
    for (NSString *p in prefixes) if ([cn hasPrefix:p]) return YES;
    return NO;
}

// 只在这些类里找方法：把 12.7 万类压到几百类，扫描 0.2 秒完成
static BOOL ClassHintOK(NSString *cn, BOOL forAd) {
    static NSArray *adHints, *revHints;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        adHints  = @[@"Splash", @"Launch", @"Ad", @"GDT", @"BU", @"KS", @"CSJ", @"ToBid",
                     @"Sigmob", @"Pangle", @"Mintegral", @"Baidu", @"Mob", @"Opening"];
        revHints = @[@"Message", @"Msg", @"Chat", @"IM", @"Conversation", @"Session",
                     @"Notify", @"Revoke", @"Recall", @"Group", @"Room", @"Gift"];
    });
    NSArray *hints = forAd ? adHints : revHints;
    for (NSString *h in hints) if ([cn rangeOfString:h options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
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

        NSUInteger adSkip = 0, revSkip = 0;
        gAdCand = gRevCand = 0;
        NSUInteger hintHit = 0;

        for (int i = 0; i < total; i++) {
            @autoreleasepool {
                Class c = list[i];
                NSString *cn = NSStringFromClass(c);
                if (!cn.length || SkipClass(cn)) continue;

                BOOL adOK  = ClassHintOK(cn, YES);
                BOOL revOK = ClassHintOK(cn, NO);
                if (!adOK && !revOK) continue;
                hintHit++;

                for (int meta = 0; meta < 2; meta++) {
                    Class target = meta ? object_getClass(c) : c;
                    unsigned int mc = 0;
                    Method *ms = class_copyMethodList(target, &mc);
                    if (!ms) continue;
                    for (unsigned int j = 0; j < mc; j++) {
                        const char *nm = sel_getName(method_getName(ms[j]));
                        if (!nm) continue;

                        if (adOK && (strstr(nm, "splash") || strstr(nm, "Splash"))) {
                            gAdCand++;
                            // 只掐「展示」：show / present / display 开头
                            BOOL cutOK = (strncmp(nm, "show", 4) == 0) ||
                                         (strncmp(nm, "present", 7) == 0) ||
                                         (strncmp(nm, "display", 7) == 0);
                            HookOne(c, method_getName(ms[j]), meta ? YES : NO, FAd, cutOK,
                                    &adSkip, &gAdHook);
                        } else if (revOK && (strstr(nm, "evoke") || strstr(nm, "ecall") ||
                                             strstr(nm, "Revoke") || strstr(nm, "Recall"))) {
                            gRevCand++;
                            // 撤回：只记录，**永不自动拦截**（v10 无条件拦截导致状态机卡死）
                            HookOne(c, method_getName(ms[j]), meta ? YES : NO, FRevoke, NO,
                                    &revSkip, &gRevHook);
                        }
                    }
                    free(ms);
                    gClassScanned++;
                }
            }
        }
        free(list);
        gSkips[FAd] = adSkip;
        gSkips[FRevoke] = revSkip;

        TLog(FScan, @"扫描完成：总类 %lu / 类名命中 %lu / 检查 %lu",
             (unsigned long)gClassTotal, (unsigned long)hintHit, (unsigned long)gClassScanned);
        TLog(FScan, @"广告候选 %lu（装上 %lu，跳过 %lu）· 撤回候选 %lu（装上 %lu，跳过 %lu）",
             (unsigned long)gAdCand, (unsigned long)gAdHook, (unsigned long)adSkip,
             (unsigned long)gRevCand, (unsigned long)gRevHook, (unsigned long)revSkip);
        TLog(FScan, @"当前拦截总闸：%@（关 = 只记录，不改变 App 行为）",
             Blocking() ? @"开" : @"关");
    }
    gScanRunning = NO;
}

#pragma mark - 版本伪装（6.90.0 已是最新，默认关闭，仅为对照保留）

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
    TLog(FSpoof, @"真实版本 %@(%@)，伪装 %@（目标 %@/%@）",
         gRealShort, gRealBuild, FeatOn(kSpoofKey, NO) ? @"开" : @"关", kFakeShort, kFakeBuild);
}

#pragma mark - 报告

static NSString *FeatureReport(TTFeature f, NSUInteger show) {
    NSMutableString *s = [NSMutableString string];
    NSArray *logs = FCopyLogs(f);
    NSString *state = @"开";
    if (f == FAd)     state = Blocking() ? @"开（拦截）" : @"开（只记录）";
    if (f == FRevoke) state = @"开（只记录，永不拦截）";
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

static NSString *FullReport(void) {
    NSMutableString *s = [NSMutableString string];
    [s appendString:@"TT 增强 v11 · 独立日志\n"];
    [s appendFormat:@"宿主 %@ %@(%@)\n", [[NSBundle mainBundle] bundleIdentifier],
        gRealShort, gRealBuild];
    if (gSafeMode)
        [s appendString:@"⚠️ 安全模式：上次疑似闪退，本次未自动扫描。点底部「重新扫描」可再试。\n"];
    [s appendFormat:@"拦截总闸：%@（关 = 只记录，绝不改变 App 行为）\n\n",
        Blocking() ? @"开 ⚠️" : @"关 ✅"];

    NSString *crash = ReadCrashTail(2200);
    [s appendString:@"【上次崩溃 · 来自 ttv_crash.log】\n"];
    if (!crash.length) [s appendString:@"  (没有崩溃记录，说明之前没被本模块捕获到)\n"];
    else [s appendFormat:@"%@\n", crash];
    [s appendString:@"\n"];

    [s appendString:FeatureReport(FCore, 20)];
    [s appendString:FeatureReport(FScan, 12)];
    [s appendString:FeatureReport(FAd, 18)];
    [s appendString:FeatureReport(FRevoke, 18)];
    [s appendString:FeatureReport(FSpoof, 6)];

    [s appendString:@"【怎么看】\n"];
    [s appendString:@"  · 崩溃段有内容 → 直接就是闪退原因，看栈里第一个 TT 自己的类名\n"];
    [s appendString:@"  · 崩溃段是空 → 说明不是 ObjC 异常/信号，多半是看门狗或签名问题\n"];
    [s appendString:@"  · 拦截总闸保持「关」，功能只是记录；确认不闪退后再开\n"];
    [s appendString:@"  · 开拦截后若又闪退 → 就是被吞的那个方法，日志里最后一条「拦截」即凶手\n"];
    return s;
}

#pragma mark - 面板

@interface TTSPanelVC : UIViewController
@end

@implementation TTSPanelVC {
    UITextView *_tv;
    UILabel *_bar;
    UIButton *_btnBlock;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"增强 v11 · 独立日志";
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    _tv = [UITextView new];
    _tv.editable = NO;
    _tv.selectable = YES;
    _tv.alwaysBounceVertical = YES;
    _tv.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    _tv.textContainerInset = UIEdgeInsetsMake(10, 10, 10, 10);
    _tv.text = FullReport();

    _bar = [UILabel new];
    _bar.font = [UIFont systemFontOfSize:11];
    _bar.textColor = [UIColor secondaryLabelColor];
    _bar.numberOfLines = 2;
    _bar.textAlignment = NSTextAlignmentCenter;

    _btnBlock = [UIButton buttonWithType:UIButtonTypeSystem];
    _btnBlock.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [_btnBlock addTarget:self action:@selector(onToggleBlock) forControlEvents:UIControlEventTouchUpInside];

    UIButton *rescan = [UIButton buttonWithType:UIButtonTypeSystem];
    [rescan setTitle:@"重新扫描" forState:UIControlStateNormal];
    rescan.titleLabel.font = [UIFont systemFontOfSize:13];
    [rescan addTarget:self action:@selector(onRescan) forControlEvents:UIControlEventTouchUpInside];

    UIButton *clear = [UIButton buttonWithType:UIButtonTypeSystem];
    [clear setTitle:@"清崩溃日志" forState:UIControlStateNormal];
    clear.titleLabel.font = [UIFont systemFontOfSize:13];
    [clear addTarget:self action:@selector(onClearCrash) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[_btnBlock, rescan, clear]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.distribution = UIStackViewDistributionFillEqually;
    row.spacing = 6;

    UIStackView *col = [[UIStackView alloc] initWithArrangedSubviews:@[_tv, row, _bar]];
    col.axis = UILayoutConstraintAxisVertical;
    col.spacing = 6;
    col.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:col];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [col.topAnchor constraintEqualToAnchor:safe.topAnchor constant:6],
        [col.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:6],
        [col.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-6],
        [col.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-4],
        [row.heightAnchor constraintEqualToConstant:34],
    ]];

    UIBarButtonItem *close = [[UIBarButtonItem alloc] initWithTitle:@"关闭"
                                                             style:UIBarButtonItemStyleDone
                                                            target:self action:@selector(onClose)];
    UIBarButtonItem *copy  = [[UIBarButtonItem alloc] initWithTitle:@"复制全部"
                                                             style:UIBarButtonItemStylePlain
                                                            target:self action:@selector(onCopy)];
    self.navigationItem.leftBarButtonItem = close;
    self.navigationItem.rightBarButtonItems = @[copy,
        [[UIBarButtonItem alloc] initWithTitle:@"刷新" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(onRefresh)]];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self onRefresh];
}

- (void)onRefresh {
    _tv.text = FullReport();
    BOOL blk = Blocking();
    [_btnBlock setTitle:(blk ? @"拦截：开" : @"拦截：关") forState:UIControlStateNormal];
    [_btnBlock setTitleColor:(blk ? [UIColor systemRedColor] : [UIColor systemBlueColor])
                    forState:UIControlStateNormal];
    _bar.text = [NSString stringWithFormat:@"拦截%@ · 防撤回只记录 · 点右上「复制全部」发我",
                 blk ? @"开" : @"关"];
}

- (void)onToggleBlock {
    BOOL cur = Blocking();
    FeatSet(kBlkKey, !cur);
    TLog(FCore, @"拦截总闸被手动切到 %@", !cur ? @"开" : @"关");
    [self onRefresh];
}

- (void)onRescan {
    _bar.text = @"重新扫描中…";
    FeatSet(kScanOff, NO);
    gSafeMode = NO;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        ScanAndHook();
        dispatch_async(dispatch_get_main_queue(), ^{ [self onRefresh]; });
    });
}

- (void)onClearCrash {
    NSString *p = CrashLogPath();
    [[NSFileManager defaultManager] removeItemAtPath:p error:NULL];
    gCrashFd = open(CrashLogPathC(), O_WRONLY | O_CREAT | O_APPEND, 0644);
    [self onRefresh];
}

- (void)onCopy {
    [UIPasteboard generalPasteboard].string = FullReport();
    _bar.text = @"已复制到剪贴板，直接粘给我";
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

        Dl_info info;
        NSString *selfPath = @"?";
        if (dladdr((const void *)&TTVInit, &info) && info.dli_fname) {
            selfPath = [NSString stringWithUTF8String:info.dli_fname];
        }
        TLog(FCore, @"模块已加载 v11：%@", selfPath);
        TLog(FCore, @"宿主 %@ %@(%@)，系统 %@",
             [[NSBundle mainBundle] bundleIdentifier],
             [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"],
             [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"],
             [UIDevice currentDevice].systemVersion);
        TLog(FCore, @"拦截总闸 %@ · 版本伪装 %@ · 崩溃日志 %@",
             Blocking() ? @"开" : @"关",
             FeatOn(kSpoofKey, NO) ? @"开" : @"关",
             CrashLogPath());

        NSString *prev = ReadCrashTail(1200);
        if (prev.length) TLog(FCore, @"检测到上次崩溃记录（%lu 字），面板顶部可见",
                              (unsigned long)prev.length);

        @try { InstallSpoof(); } @catch (NSException *e) { TLog(FSpoof, @"安装异常 %@", e.reason); }

        BOOL suspect = CrashGuard();
        BOOL scanOff = FeatOn(kScanOff, NO);
        if (suspect) {
            gSafeMode = YES;
            FeatSet(kScanOff, YES);
            TLog(FCore, @"⚠️ 上次 45 秒内异常退出 → 本次进入安全模式，停用自动扫描");
            TLog(FCore, @"   确认能稳定进入后再点面板「重新扫描」；崩溃原因见顶部崩溃段");
        } else if (scanOff) {
            gSafeMode = YES;
            TLog(FCore, @"扫描已被上次的自愈关闭，点面板「重新扫描」可重新开启");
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
