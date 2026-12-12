//
//  TTVoiceTweak.m — TT语音 6.90.0 增强模块 v14
//
//  v13 相对 v12 的变化：
//    1. 功能从 3 个扩到 11 个，全部表驱动（kFeat[] 一张表决定面板、开关、日志通道）。
//    2. hook 引擎升级为「类型感知」：除对象参数外，也支持整型参数（q/i/I/B…），
//       因此能挂 setBadgeNumber:forKey: 这类带标量参数的方法。
//       浮点/结构体参数一律跳过（寄存器约定不同，硬挂必崩）。
//    3. 每个功能一条独立日志通道，日志页用横向 chip 切通道。
//    4. 所有 hook 都是精确白名单（类名+方法名写死），取不到就跳过并计数，
//       不再对全库盲扫（v10/v11 闪退就是盲扫扫到 Swift 类导致的）。
//
//  仍未做（故意不做）：任何带 Risk / JailBreak / deviceId / 支付 / 余额 的方法。
//  这些碰了要么封号要么违法，且服务端校验，本地改了也没用。
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <string.h>
#import <strings.h>
#import <stdio.h>
#import <unistd.h>
#import <fcntl.h>
#import <signal.h>
#import <time.h>
#import <execinfo.h>
#import <mach-o/dyld.h>
#include <stdarg.h>
#include <stdlib.h>

#pragma mark - 日志通道

typedef NS_ENUM(NSInteger, TTLogCh) {
    ChCore = 0,   // 模块自身
    ChScan,       // 安装 / 扫描
    ChSplash,     // 开屏广告
    ChInter,      // 插屏广告
    ChReward,     // 激励视频
    ChRoomAd,     // 房间推广
    ChRecall,     // 撤回留痕
    ChRevoke,     // 防撤回
    ChGift,       // 礼物动画
    ChBadge,      // 红点
    ChKeyword,    // 关键词屏蔽
    ChBarrage,    // 弹幕
    ChTheme,      // 主题
    ChSpoof,      // 版本伪装
    ChCrash,      // 崩溃
    ChCount
};

static NSString *ChName(TTLogCh c) {
    switch (c) {
        case ChCore:   return @"核心";
        case ChScan:   return @"安装";
        case ChSplash: return @"开屏广告";
        case ChInter:  return @"插屏广告";
        case ChReward: return @"激励视频";
        case ChRoomAd: return @"房间推广";
        case ChRecall: return @"撤回留痕";
        case ChRevoke: return @"防撤回";
        case ChGift:   return @"礼物动画";
        case ChBadge:  return @"红点";
        case ChKeyword: return @"关键词";
        case ChBarrage: return @"弹幕";
        case ChTheme:  return @"主题";
        case ChSpoof:  return @"版本伪装";
        case ChCrash:  return @"崩溃";
        default:       return @"其他";
    }
}

static NSUInteger ChCap(TTLogCh c) {
    switch (c) {
        case ChCore:   return 150;
        case ChScan:   return 80;
        case ChRecall: return 120;
        case ChRevoke: return 80;
        case ChSplash:
        case ChInter:
        case ChReward: return 60;
        case ChGift:   return 60;
        case ChKeyword: return 60;
        case ChBarrage: return 40;
        case ChBadge:  return 40;
        default:       return 30;
    }
}

static NSMutableArray *gLogs[ChCount];
static NSUInteger      gHit[ChCount];
static NSUInteger      gDrop[ChCount];
static NSObject       *gLock;
static CFAbsoluteTime  gT0;

static NSString *TS(void) {
    if (gT0 <= 0) return @"[  0.000]";
    return [NSString stringWithFormat:@"[%7.3f]", CFAbsoluteTimeGetCurrent() - gT0];
}

static void TLog(TTLogCh ch, NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    if (!body) return;
    NSString *line = [NSString stringWithFormat:@"%@ %@", TS(), body];

    if (!gLock) gLock = [NSObject new];
    @synchronized (gLock) {
        if (!gLogs[ch]) gLogs[ch] = [NSMutableArray array];
        [gLogs[ch] addObject:line];
        while (gLogs[ch].count > ChCap(ch)) [gLogs[ch] removeObjectAtIndex:0];
        gHit[ch]++;
        if (gHit[ch] > 800) gDrop[ch]++;
    }
    if (gHit[ch] <= 500) NSLog(@"[TTV/%@] %@", ChName(ch), line);
}

static NSArray *ChLogs(TTLogCh ch) {
    if (!gLock) gLock = [NSObject new];
    @synchronized (gLock) {
        return gLogs[ch] ? [gLogs[ch] copy] : @[];
    }
}

#pragma mark - 功能表

typedef NS_ENUM(NSInteger, TTFeat) {
    FeatSplash = 0,
    FeatInter,
    FeatReward,
    FeatRoomAd,
    FeatRecall,
    FeatRevoke,
    FeatGift,
    FeatBadge,
    FeatKeyword,
    FeatBarrage,
    FeatDark,
    FeatLight,
    FeatSpoof,
    FeatCount
};

typedef struct {
    const char *key;      // NSUserDefaults 键
    const char *title;    // 面板标题
    const char *desc;     // 面板副标题
    BOOL        defOn;    // 默认开关
    BOOL        risky;    // 实验性（面板标"实验"）
    TTLogCh     ch;       // 独立日志通道
} FeatMeta;

static const FeatMeta kFeat[FeatCount] = {
    [FeatSplash] = {"ttvc_f_ad_splash", "开屏广告",   "拦住广告 SDK 的开屏展示调用",        YES, NO,  ChSplash},
    [FeatInter]  = {"ttvc_f_ad_inter",  "插屏广告",   "拦住插屏 / 全屏广告的展示调用",      YES, NO,  ChInter},
    [FeatReward] = {"ttvc_f_ad_reward", "激励视频",   "拦住激励视频展示，看广告领奖会失效", YES, NO,  ChReward},
    [FeatRoomAd] = {"ttvc_f_room_ad",   "房间推广",   "跳过房间广告配置处理",              NO,  YES, ChRoomAd},
    [FeatRecall] = {"ttvc_f_recall",    "撤回留痕",   "只记录删除 / 撤回调用，不改行为",    YES, NO,  ChRecall},
    [FeatRevoke] = {"ttvc_f_revoke",    "防撤回",     "拦住删除调用，消息留在本地",        NO,  YES, ChRevoke},
    [FeatGift]   = {"ttvc_f_gift",      "礼物动画",   "礼物照收，动画视图隐藏",            NO,  YES, ChGift},
    [FeatBadge]  = {"ttvc_f_badge",     "红点清零",   "徽标数字强制写 0",                  NO,  YES, ChBadge},
    [FeatKeyword] = {"ttvc_f_keyword",  "关键词屏蔽", "含关键词的文本在本地显示为空",      NO,  YES, ChKeyword},
    [FeatBarrage] = {"ttvc_f_barrage",  "弹幕增强",   "改写弹幕字号与颜色",                NO,  YES, ChBarrage},
    [FeatDark]   = {"ttvc_f_dark",      "强制深色",   "所有窗口切 Dark 外观",              NO,  YES, ChTheme},
    [FeatLight]  = {"ttvc_f_light",     "强制浅色",   "所有窗口切 Light 外观",             NO,  YES, ChTheme},
    [FeatSpoof]  = {"ttvc_f_spoof",     "版本伪装",   "Bundle 版本号改成目标值",           NO,  YES, ChSpoof},
};

static BOOL gFeat[FeatCount];
static NSString *FKey(TTFeat f) { return [NSString stringWithUTF8String:kFeat[f].key]; }
static NSString *FName(TTFeat f) { return [NSString stringWithUTF8String:kFeat[f].title]; }

static void FeatLoad(void) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    for (int i = 0; i < FeatCount; i++) {
        id v = [u objectForKey:FKey((TTFeat)i)];
        gFeat[i] = v ? [v boolValue] : kFeat[i].defOn;
    }
}

static void FeatSet(TTFeat f, BOOL on) {
    gFeat[f] = on;
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u setObject:@(on) forKey:FKey(f)];
    [u synchronize];
}

static BOOL FeatOn(TTFeat f) { return gFeat[f]; }

#pragma mark - 崩溃自证

static int   gCrashFd = -1;
static char  gCrashPathBuf[1024];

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

static void CW(const char *s, size_t n) {
    if (gCrashFd >= 0 && s && n) { write(gCrashFd, s, n); fsync(gCrashFd); }
}

static void CWS(NSString *s) {
    if (!s.length) return;
    const char *c = s.UTF8String;
    if (c) CW(c, strlen(c));
}

static void TTExceptionHandler(NSException *e) {
    @autoreleasepool {
        CWS([NSString stringWithFormat:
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
    CW(buf, (size_t)n);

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

    static char altStack[SIGSTKSZ * 2];
    stack_t ss;
    ss.ss_sp = altStack;
    ss.ss_size = sizeof altStack;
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

#pragma mark - 类型编码解析

static const char *SkipEncType(const char *p) {
    if (!p || !*p) return p;
    while (*p && strchr("rnNoORVA", *p)) p++;
    if (!*p) return p;
    switch (*p) {
        case '^':
            return SkipEncType(p + 1);
        case '@': {
            p++;
            if (*p == '?') { p++; break; }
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

// 返回值类别
#define RET_VOID 0
#define RET_BOOL 1

/// 解析签名。返回 NO 表示不可安全 hook。
/// 拒绝：无编码 / 返回非 void 非 BOOL / 参数含浮点或结构体 / 参数超过 4 个
static BOOL AnalyzeSig(Method m, int *outN, int *outRet, BOOL *outHasBlock, int *reason) {
    *outN = 0; *outRet = RET_VOID; *outHasBlock = NO; *reason = 0;
    const char *enc = method_getTypeEncoding(m);
    if (!enc || !*enc) { *reason = 1; return NO; }

    const char *p = enc;
    while (*p && strchr("rnNoORVA", *p)) p++;
    char rc = *p;
    if (rc == 'v') *outRet = RET_VOID;
    else if (rc == 'B' || rc == 'c' || rc == 'i' || rc == 'q' ||
             rc == 'I' || rc == 'Q' || rc == 's' || rc == 'S') *outRet = RET_BOOL;
    else { *reason = 2; return NO; }        // 指针/结构/浮点返回：一律放弃

    p = SkipEncType(p);
    SkipEncOffset(&p);                       // 返回值帧大小

    int argc = 0;
    while (*p) {
        const char *t = p;
        while (*t && strchr("rnNoORVA", *t)) t++;
        if (!*t) break;
        char c = *t;

        // 浮点 / 结构体 / 数组 参数：寄存器约定不同，跳过
        if (c == 'f' || c == 'd' || c == 'D' || c == '{' || c == '(' || c == '[') {
            *reason = 5; return NO;
        }
        if (argc >= 2) {
            if (c == '@') {
                if (*(t + 1) == '?') *outHasBlock = YES;
            } else if (!strchr("qQiIsSBcC#:*^", c)) {
                *reason = 3; return NO;
            }
        }
        p = SkipEncType(p);
        SkipEncOffset(&p);
        argc++;
        if (argc > 12) { *reason = 3; return NO; }
    }

    int n = argc >= 2 ? argc - 2 : 0;
    if (n > 4) { *reason = 4; return NO; }
    *outN = n;
    return YES;
}

#pragma mark - hook 引擎

static NSMutableSet *gInstalled;        // 已装 Method
static NSUInteger gHookOK, gHookMiss;
static NSUInteger gFeatHook[FeatCount];
static BOOL gInstallRunning;

static void HideAnimView(id self) {
    SEL g = sel_registerName("animateView");
    if (![self respondsToSelector:g]) return;
    id v = ((id (*)(id, SEL))objc_msgSend)(self, g);
    if ([v isKindOfClass:[UIView class]]) ((UIView *)v).hidden = YES;
}

static void HookMethod(Class cls, SEL sel, BOOL isMeta, TTFeat feat, BOOL canBlock,
                       const char *note) {
    if (!cls || !sel) { gHookMiss++; return; }
    Method m = isMeta ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
    if (!m) { gHookMiss++; return; }

    int n = 0, ret = 0, reason = 0; BOOL hasBlock = NO;
    if (!AnalyzeSig(m, &n, &ret, &hasBlock, &reason)) { gHookMiss++; return; }
    if (ret != RET_VOID && (n == 0 || n >= 3)) { gHookMiss++; return; }

    if (!gInstalled) gInstalled = [NSMutableSet set];
    NSValue *key = [NSValue valueWithPointer:(const void *)m];
    @synchronized (gInstalled) {
        if ([gInstalled containsObject:key]) return;
        [gInstalled addObject:key];
    }

    BOOL canCut = canBlock && !hasBlock;
    IMP orig = method_getImplementation(m);
    const char *cnc = class_getName(cls);
    const char *snc = sel_getName(sel);
    NSString *cn = cnc ? [NSString stringWithUTF8String:cnc] : @"?";
    NSString *sn = snc ? [NSString stringWithUTF8String:snc] : @"?";
    char sig = isMeta ? '+' : '-';
    NSString *noteS = note ? [NSString stringWithUTF8String:note] : @"";

#define HIT_PRE()                                                                     \
    BOOL logOn_ = (feat == FeatRecall)                                                \
                    ? (FeatOn(FeatRecall) || FeatOn(FeatRevoke))                      \
                    : FeatOn(feat);                                                   \
    if (logOn_) {                                                                     \
        if (feat == FeatRecall) {                                                     \
            TLog(ChRecall, @"%@%c[%@ %@] %@",                                         \
                 FeatOn(FeatRevoke) ? @"记录(将拦) " : @"记录 ", sig, cn, sn, noteS); \
        } else if (feat == FeatGift) {                                                \
            TLog(ChGift, @"隐藏动画 %c[%@ %@]", sig, cn, sn);                          \
        } else {                                                                      \
            TLog(kFeat[feat].ch, @"命中 %c[%@ %@] %@", sig, cn, sn, noteS);            \
        }                                                                             \
    }                                                                                 \
    BOOL cut_ = canCut && ((feat == FeatRecall) ? FeatOn(FeatRevoke) : FeatOn(feat)); \
    if (cut_) TLog((feat == FeatRecall) ? ChRevoke : kFeat[feat].ch,                  \
                   @"已拦下 %c[%@ %@]", sig, cn, sn);

#define CALL0_VOID                                                                    \
    if (!cut_) {                                                                      \
        @try { ((void (*)(id, SEL))orig)(self, _cmd); }                               \
        @catch (NSException *e) {}                                                    \
    }

#define CALL1_VOID(A1)                                                                \
    if (!cut_) {                                                                      \
        @try { ((void (*)(id, SEL, uint64_t))orig)(self, _cmd, A1); }                 \
        @catch (NSException *e) {}                                                    \
    }

#define CALL2_VOID(A1, A2)                                                            \
    if (!cut_) {                                                                      \
        @try { ((void (*)(id, SEL, uint64_t, uint64_t))orig)(self, _cmd, A1, A2); }   \
        @catch (NSException *e) {}                                                    \
    }

#define CALL3_VOID(A1, A2, A3)                                                        \
    if (!cut_) {                                                                      \
        @try { ((void (*)(id, SEL, uint64_t, uint64_t, uint64_t))orig)                \
                 (self, _cmd, A1, A2, A3); }                                          \
        @catch (NSException *e) {}                                                    \
    }

#define CALL4_VOID(A1, A2, A3, A4)                                                    \
    if (!cut_) {                                                                      \
        @try { ((void (*)(id, SEL, uint64_t, uint64_t, uint64_t, uint64_t))orig)      \
                 (self, _cmd, A1, A2, A3, A4); }                                      \
        @catch (NSException *e) {}                                                    \
    }

#define CALL1_BOOL(A1)                                                                \
    BOOL r_ = NO;                                                                     \
    if (!cut_) {                                                                      \
        @try { r_ = ((BOOL (*)(id, SEL, uint64_t))orig)(self, _cmd, A1); }            \
        @catch (NSException *e) {}                                                    \
    }                                                                                 \
    return r_;

#define CALL2_BOOL(A1, A2)                                                            \
    BOOL r_ = NO;                                                                     \
    if (!cut_) {                                                                      \
        @try { r_ = ((BOOL (*)(id, SEL, uint64_t, uint64_t))orig)(self, _cmd, A1, A2); } \
        @catch (NSException *e) {}                                                    \
    }                                                                                 \
    return r_;

    switch (n) {
        case 0: {
            method_setImplementation(m, imp_implementationWithBlock(^(id self, SEL _cmd) {
                HIT_PRE();
                if (feat == FeatGift) HideAnimView(self);
                CALL0_VOID;
            }));
            break;
        }
        case 1: {
            if (ret == RET_VOID) {
                method_setImplementation(m, imp_implementationWithBlock(^(id self, SEL _cmd, uint64_t a1) {
                    // 红点：单参数写数字的方法，直接把值改成 0
                    if (feat == FeatBadge && FeatOn(FeatBadge)) {
                        TLog(ChBadge, @"清零 %c[%@ %@]", sig, cn, sn);
                        @try { ((void (*)(id, SEL, uint64_t))orig)(self, _cmd, 0); }
                        @catch (NSException *e) {}
                        return;
                    }
                    HIT_PRE();
                    if (feat == FeatGift) HideAnimView(self);
                    CALL1_VOID(a1);
                }));
            } else {
                method_setImplementation(m, imp_implementationWithBlock(^BOOL(id self, SEL _cmd, uint64_t a1) {
                    HIT_PRE();
                    CALL1_BOOL(a1);
                }));
            }
            break;
        }
        case 2: {
            if (ret == RET_VOID) {
                method_setImplementation(m, imp_implementationWithBlock(^(id self, SEL _cmd, uint64_t a1, uint64_t a2) {
                    if (feat == FeatBadge && FeatOn(FeatBadge)) {
                        TLog(ChBadge, @"清零 %c[%@ %@] key=%@", sig, cn, sn, (__bridge id)(void *)a2);
                        @try { ((void (*)(id, SEL, uint64_t, uint64_t))orig)(self, _cmd, 0, a2); }
                        @catch (NSException *e) {}
                        return;
                    }
                    HIT_PRE();
                    if (feat == FeatGift) HideAnimView(self);
                    CALL2_VOID(a1, a2);
                }));
            } else {
                method_setImplementation(m, imp_implementationWithBlock(^BOOL(id self, SEL _cmd, uint64_t a1, uint64_t a2) {
                    HIT_PRE();
                    CALL2_BOOL(a1, a2);
                }));
            }
            break;
        }
        case 3: {
            method_setImplementation(m, imp_implementationWithBlock(^(id self, SEL _cmd, uint64_t a1, uint64_t a2, uint64_t a3) {
                HIT_PRE();
                CALL3_VOID(a1, a2, a3);
            }));
            break;
        }
        default: {
            method_setImplementation(m, imp_implementationWithBlock(^(id self, SEL _cmd, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) {
                HIT_PRE();
                CALL4_VOID(a1, a2, a3, a4);
            }));
            break;
        }
    }
#undef HIT_PRE
#undef CALL0_VOID
#undef CALL1_VOID
#undef CALL2_VOID
#undef CALL3_VOID
#undef CALL4_VOID
#undef CALL1_BOOL
#undef CALL2_BOOL

    gHookOK++;
    gFeatHook[feat]++;
    TLog(ChScan, @"已装 %c[%@ %@] → %@ %@", sig, cn, sn, FName(feat),
         canCut ? @"(可拦)" : @"(只记录)");
}

#pragma mark - 广告 SDK

static BOOL AdClassPrefix(const char *cn) {
    static const char *pfx[] = {"CSJ", "BU", "GDT", "BeiZi", "Oct", "Sigmob",
                                "KS", "XAd", "BaiduMob", "Pangle", "Mintegral", "ToBid"};
    for (size_t i = 0; i < sizeof(pfx) / sizeof(pfx[0]); i++) {
        size_t L = strlen(pfx[i]);
        if (strncmp(cn, pfx[i], L) == 0) return YES;
    }
    return NO;
}

static TTFeat AdFeatForClass(const char *cn) {
    if (strcasestr(cn, "Splash")) return FeatSplash;
    if (strcasestr(cn, "Interstitial") || strcasestr(cn, "FullScreen")) return FeatInter;
    if (strcasestr(cn, "Reward")) return FeatReward;
    return FeatCount;
}

static BOOL AdShowSel(const char *sn) {
    if (!sn) return NO;
    return strncasecmp(sn, "show", 4) == 0 ||
           strncasecmp(sn, "present", 7) == 0 ||
           strncasecmp(sn, "display", 7) == 0;
}

static void InstallAdHooks(void) {
    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)(total + 1));
    if (!list) return;
    total = objc_getClassList(list, total);

    NSUInteger classHit = 0, cand = 0;
    for (int i = 0; i < total; i++) {
        @autoreleasepool {
            @try {
                Class c = list[i];
                if (!c) continue;
                const char *cn = class_getName(c);
                if (!cn || !*cn || strchr(cn, '.')) continue;     // Swift 类不碰
                if (!AdClassPrefix(cn)) continue;
                TTFeat feat = AdFeatForClass(cn);
                if (feat >= FeatCount) continue;
                classHit++;

                unsigned int mc = 0;
                Method *ms = class_copyMethodList(c, &mc);
                if (!ms) continue;
                for (unsigned int j = 0; j < mc; j++) {
                    const char *sn = sel_getName(method_getName(ms[j]));
                    if (!AdShowSel(sn)) continue;
                    cand++;
                    HookMethod(c, method_getName(ms[j]), NO, feat, YES, "ad-sdk");
                }
                free(ms);
            } @catch (NSException *e) {
                TLog(ChScan, @"广告类异常 %@", e.reason);
            }
        }
    }
    free(list);
    TLog(ChScan, @"广告 SDK：匹配类 %lu · 展示候选 %lu · 已装 %lu/%lu",
         (unsigned long)classHit, (unsigned long)cand,
         (unsigned long)(gFeatHook[FeatSplash] + gFeatHook[FeatInter] + gFeatHook[FeatReward]),
         (unsigned long)gHookOK);
}

#pragma mark - 业务 hook

static void InstallMsgHooks(void) {
    // 撤回 / 删除链路：服务层 → DAO → UI 回调
    Class svc = objc_getClass("TTIMService");
    HookMethod(svc, sel_registerName("deleteMessage:"), NO, FeatRecall, YES, "im-service");

    Class dao = objc_getClass("IMMessageDao");
    HookMethod(dao, sel_registerName("deleteMessage:"), NO, FeatRecall, YES, "im-dao");

    Class vc = objc_getClass("MessageViewController");
    HookMethod(vc, sel_registerName("conversation:onDeleteMessage:"), NO, FeatRecall, YES, "im-ui");

    Class svc2 = objc_getClass("TTIMService");
    HookMethod(svc2, sel_registerName("deleteServerMessage:completion:"), NO, FeatRecall, NO, "im-server");
}

static void InstallGiftHooks(void) {
    Class ga = objc_getClass("TTGiftAnimator");
    if (!ga) { gHookMiss += 4; return; }
    static const char *sels[] = {"play", "playForMp4", "playForLottie", "playForDefault"};
    for (size_t i = 0; i < sizeof(sels) / sizeof(sels[0]); i++) {
        HookMethod(ga, sel_registerName(sels[i]), NO, FeatGift, NO, "gift-anim");
    }
}

static void InstallBadgeHooks(void) {
    Class bc = objc_getClass("TTBadgeCenter");
    HookMethod(bc, sel_registerName("setBadgeNumber:forKey:"), NO, FeatBadge, YES, "badge");

    // 第二层：节点级清零，防止某个入口绕过 Center 直接写节点
    Class node = objc_getClass("TTBadgeNode");
    HookMethod(node, sel_registerName("setBadgeNumber:"), NO, FeatBadge, YES, "badge-node");
    HookMethod(node, sel_registerName("setTotalNumber:"), NO, FeatBadge, YES, "badge-node");
    HookMethod(node, sel_registerName("refreshTotalNumber"), NO, FeatBadge, YES, "badge-node");
}

static void InstallRoomAdHooks(void) {
    Class msg = objc_getClass("TTChannelWatchLiveAdvConfigMsg");
    HookMethod(msg, sel_registerName("preDeal"), NO, FeatRoomAd, YES, "room-ad");
}

#pragma mark - 关键词屏蔽

static NSArray<NSString *> *gKeywords;
static void (*gOrigLabelSetText)(id, SEL, NSString *);

static void LoadKeywords(void) {
    NSArray *a = [[NSUserDefaults standardUserDefaults] arrayForKey:@"ttvc_keywords"];
    NSMutableArray *m = [NSMutableArray array];
    for (id v in a) {
        if (![v isKindOfClass:[NSString class]]) continue;
        NSString *s = [(NSString *)v stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (s.length >= 1 && s.length <= 40) [m addObject:s];
    }
    gKeywords = [m copy];
}

static void SaveKeywords(NSArray<NSString *> *list) {
    [[NSUserDefaults standardUserDefaults] setObject:(list ?: @[]) forKey:@"ttvc_keywords"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    LoadKeywords();
}

static void TTVSetText(id self, SEL _cmd, NSString *text) {
    if (gFeat[FeatKeyword] && text.length > 0 && text.length <= 300 && gKeywords.count) {
        for (NSString *kw in gKeywords) {
            if ([text containsString:kw]) {
                TLog(ChKeyword, @"屏蔽：%@", text.length > 60 ? [text substringToIndex:60] : text);
                if (gOrigLabelSetText) gOrigLabelSetText(self, _cmd, @"");
                return;
            }
        }
    }
    if (gOrigLabelSetText) gOrigLabelSetText(self, _cmd, text);
}

static void InstallKeywordHooks(void) {
    LoadKeywords();
    Method m = class_getInstanceMethod([UILabel class], @selector(setText:));
    if (!m) { gHookMiss++; return; }
    gOrigLabelSetText = (void *)method_getImplementation(m);
    method_setImplementation(m, (IMP)TTVSetText);
    gHookOK++;
    gFeatHook[FeatKeyword]++;
    TLog(ChScan, @"已装 -[UILabel setText:] → 关键词屏蔽（当前词表 %lu 个）",
         (unsigned long)gKeywords.count);
}

#pragma mark - 弹幕

static void (*gOrigBarrageReceive)(id, SEL, id);
static NSUInteger gBarrageSeen;

static void TTVBarrageReceive(id self, SEL _cmd, id desc) {
    if (!gFeat[FeatBarrage] || !desc) {
        if (gOrigBarrageReceive) gOrigBarrageReceive(self, _cmd, desc);
        return;
    }
    @try {
        SEL ps = sel_registerName("params");
        if ([desc respondsToSelector:ps]) {
            id p = ((id (*)(id, SEL))objc_msgSend)(desc, ps);
            if ([p isKindOfClass:[NSDictionary class]] && [p respondsToSelector:@selector(setObject:forKey:)]) {
                NSMutableDictionary *d = (NSMutableDictionary *)p;
                NSString *txt = d[@"text"];
                if (![txt isKindOfClass:[NSString class]]) txt = d[@"kBarrageRendererDescriptorText"];
                if (gBarrageSeen < 8) {
                    TLog(ChBarrage, @"收到弹幕 text=%@ 键=%@",
                         [txt isKindOfClass:[NSString class]] ? txt : @"(无 text 键)",
                         [[d allKeys] componentsJoinedByString:@","]);
                    gBarrageSeen++;
                }
                NSInteger fs = [[NSUserDefaults standardUserDefaults] integerForKey:@"ttvc_barr_font"];
                if (fs > 0) {
                    if ([d objectForKey:@"fontSize"]) d[@"fontSize"] = @(fs);
                    if ([d objectForKey:@"font"])     d[@"font"] = @(fs);
                }
                NSInteger cc = [[NSUserDefaults standardUserDefaults] integerForKey:@"ttvc_barr_color"];
                if (cc > 0) {
                    NSArray *cols = @[[UIColor whiteColor], [UIColor yellowColor],
                                      [UIColor cyanColor], [UIColor magentaColor]];
                    if (cc - 1 < (NSInteger)cols.count) {
                        if ([d objectForKey:@"textColor"]) d[@"textColor"] = cols[cc - 1];
                    }
                }
            }
        }
    } @catch (NSException *e) {
        TLog(ChBarrage, @"改写失败 %@", e.reason);
    }
    if (gOrigBarrageReceive) gOrigBarrageReceive(self, _cmd, desc);
}

static void InstallBarrageHooks(void) {
    Class br = objc_getClass("BarrageRenderer");
    if (!br) { gHookMiss++; return; }
    Method m = class_getInstanceMethod(br, sel_registerName("receive:"));
    if (!m) { gHookMiss++; return; }
    gOrigBarrageReceive = (void *)method_getImplementation(m);
    method_setImplementation(m, (IMP)TTVBarrageReceive);
    gHookOK++;
    gFeatHook[FeatBarrage]++;
    TLog(ChScan, @"已装 -[BarrageRenderer receive:] → 弹幕增强");
}

#pragma mark - 类名探测

/// 遍历已加载类，把类名含 keyword 的类连同前几个方法写进「安装」日志。
/// 用途：主页 / 点赞分享 / 进场提示这些静态符号定位不到的界面，先在真机上探出真实类名。
static NSString *ProbeClasses(NSString *keyword) {
    if (!keyword.length) return @"请先输入关键词";
    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return @"没有可探测的类";
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)(total + 1));
    if (!list) return @"内存不足";
    total = objc_getClassList(list, total);

    NSMutableArray *hit = [NSMutableArray array];
    const char *kw = keyword.UTF8String;
    for (int i = 0; i < total && hit.count < 60; i++) {
        @autoreleasepool {
            Class c = list[i];
            if (!c) continue;
            const char *cn = class_getName(c);
            if (!cn || !*cn) continue;
            if (!strcasestr(cn, kw)) continue;

            NSMutableString *line = [NSMutableString stringWithString:
                ([NSString stringWithUTF8String:cn] ?: @"?")];
            unsigned int mc = 0;
            Method *ms = class_copyMethodList(c, &mc);
            if (ms) {
                [line appendString:@"  →  "];
                for (unsigned int j = 0; j < mc && j < 4; j++) {
                    const char *sn2 = sel_getName(method_getName(ms[j]));
                    if (sn2) [line appendFormat:@"%@ ", [NSString stringWithUTF8String:sn2]];
                }
                free(ms);
            }
            [hit addObject:line];
        }
    }
    free(list);

    NSMutableString *out = [NSMutableString stringWithFormat:@"探测「%@」命中 %lu 类", keyword, (unsigned long)hit.count];
    if (!hit.count) [out appendString:@"：没有匹配，换个关键词试试"];
    for (NSString *l in hit) {
        [out appendFormat:@"\n  %@", l];
        TLog(ChScan, @"探测 %@", l);
    }
    TLog(ChScan, @"%@", out);
    return out;
}

static void InstallAllHooks(void) {
    if (gInstallRunning) return;
    gInstallRunning = YES;
    @autoreleasepool {
        TLog(ChScan, @"===== 开始安装 hooks (v14) =====");
        @try { InstallMsgHooks(); }      @catch (NSException *e) { TLog(ChScan, @"消息 hook 异常 %@", e.reason); }
        @try { InstallGiftHooks(); }     @catch (NSException *e) { TLog(ChScan, @"礼物 hook 异常 %@", e.reason); }
        @try { InstallBadgeHooks(); }    @catch (NSException *e) { TLog(ChScan, @"红点 hook 异常 %@", e.reason); }
        @try { InstallRoomAdHooks(); }   @catch (NSException *e) { TLog(ChScan, @"房间广告 hook 异常 %@", e.reason); }
        @try { InstallKeywordHooks(); }  @catch (NSException *e) { TLog(ChScan, @"关键词 hook 异常 %@", e.reason); }
        @try { InstallBarrageHooks(); }  @catch (NSException *e) { TLog(ChScan, @"弹幕 hook 异常 %@", e.reason); }
        @try { InstallAdHooks(); }       @catch (NSException *e) { TLog(ChScan, @"广告 hook 异常 %@", e.reason); }
        TLog(ChScan, @"===== 安装完成：成功 %lu · 跳过 %lu =====",
             (unsigned long)gHookOK, (unsigned long)gHookMiss);
        NSMutableString *s = [NSMutableString stringWithString:@"各功能已装："];
        for (int i = 0; i < FeatCount; i++) {
            if (gFeatHook[i]) [s appendFormat:@"%@=%lu ", FName((TTFeat)i), (unsigned long)gFeatHook[i]];
        }
        TLog(ChScan, @"%@", s);
    }
    gInstallRunning = NO;
}

#pragma mark - 主题

static NSInteger ThemeMode(void) {
    // 0 跟随 · 1 浅色 · 2 深色
    if (FeatOn(FeatDark)) return 2;
    if (FeatOn(FeatLight)) return 1;
    return 0;
}

static void ApplyTheme(void) {
    NSInteger m = ThemeMode();
    UIUserInterfaceStyle st = (m == 2) ? UIUserInterfaceStyleDark :
                              (m == 1) ? UIUserInterfaceStyleLight :
                                         UIUserInterfaceStyleUnspecified;
    @try {
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            if (w.overrideUserInterfaceStyle != st) w.overrideUserInterfaceStyle = st;
        }
    } @catch (NSException *e) {
        TLog(ChTheme, @"应用主题异常 %@", e.reason);
    }
}

#pragma mark - 版本伪装

static NSString *const kFakeShort = @"6.90.0";
static NSString *const kFakeBuild = @"5302557";
static NSString *gRealShort = @"?";
static NSString *gRealBuild = @"?";

static id (*gOrigOIK)(id, SEL, NSString *);
static id SpoofOIK(id self, SEL _cmd, NSString *key) {
    id v = gOrigOIK ? gOrigOIK(self, _cmd, key) : nil;
    if (FeatOn(FeatSpoof) && self == [NSBundle mainBundle] && [key isKindOfClass:[NSString class]]) {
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
    TLog(ChSpoof, @"真实版本 %@(%@) · 伪装目标 %@(%@)", gRealShort, gRealBuild, kFakeShort, kFakeBuild);
}

#pragma mark - 报告

static NSString *ChReport(TTLogCh ch, NSUInteger show) {
    NSMutableString *s = [NSMutableString string];
    NSArray *logs = ChLogs(ch);
    [s appendFormat:@"【%@】累计写入 %lu 条 · 缓冲 %lu 条\n",
        ChName(ch), (unsigned long)gHit[ch], (unsigned long)logs.count];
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

static NSString *StatusSection(void) {
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"已装 hook %lu · 跳过 %lu\n", (unsigned long)gHookOK, (unsigned long)gHookMiss];
    [s appendString:@"开关："];
    for (int i = 0; i < FeatCount; i++) {
        [s appendFormat:@"%@%@ ", FName((TTFeat)i), gFeat[i] ? @"开" : @"关"];
    }
    [s appendString:@"\n\n"];
    return s;
}

static NSString *FullReport(void) {
    NSMutableString *s = [NSMutableString string];
    [s appendString:@"TT 增强 v14 · 多功能版\n"];
    [s appendFormat:@"宿主 %@ %@(%@)\n", [[NSBundle mainBundle] bundleIdentifier],
        gRealShort, gRealBuild];
    [s appendString:StatusSection()];
    [s appendString:CrashSection()];
    [s appendString:ChReport(ChCore, 25)];
    [s appendString:ChReport(ChScan, 20)];
    BOOL seen[ChCount] = {NO};
    seen[ChCore] = YES;
    seen[ChScan] = YES;
    seen[ChCrash] = YES;
    for (int i = 0; i < FeatCount; i++) {
        TTLogCh ch = kFeat[i].ch;
        if (seen[ch]) continue;
        seen[ch] = YES;
        [s appendString:ChReport(ch, 12)];
    }
    [s appendString:@"【怎么看】\n"];
    [s appendString:@"  · 安装段：某功能没装上是类名/方法名对不上，看「跳过」数\n"];
    [s appendString:@"  · 开屏/插屏/激励：命中=调用过；拦下=已掐掉\n"];
    [s appendString:@"  · 撤回留痕：记录到删除/撤回调用，说明这条链路是通的\n"];
    [s appendString:@"  · 崩溃段：栈里出现 libTTCoreSupport 才是本模块\n"];
    return s;
}

#pragma mark - 面板控件

static UIColor *BrandBlue(void) {
    return [UIColor colorWithRed:0.145 green:0.388 blue:0.922 alpha:1.0];
}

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

static UIView *SwitchRow(NSString *title, NSString *sub, BOOL on, NSInteger tag,
                         id target, SEL act) {
    UIView *row = [UIView new];
    UILabel *l = RowLabel(title, 15, UIFontWeightRegular, [UIColor labelColor]);
    l.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:l];

    UISwitch *sw = [UISwitch new];
    sw.on = on;
    sw.tag = tag;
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

#pragma mark - 面板

@interface TTSPanelVC : UIViewController
@end

@implementation TTSPanelVC {
    UISegmentedControl *_seg;
    UIView *_pageFunc;
    UIView *_pageLog;
    UITextView *_tv;
    UILabel *_stat;
    UIScrollView *_chipBar;
    TTLogCh _filter;
    NSMutableArray<UIButton *> *_chips;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"TT 增强 v14";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.navigationController.navigationBar.tintColor = BrandBlue();
    _chips = [NSMutableArray array];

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

    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"关闭" style:UIBarButtonItemStyleDone
                                        target:self action:@selector(onClose)];
    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithTitle:@"复制" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(onCopy)],
        [[UIBarButtonItem alloc] initWithTitle:@"刷新" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(onRefresh)]];
}

- (UIView *)swRow:(TTFeat)f {
    // 注意：desc 是 C 字符串且含中文，必须用 stringWithUTF8String 转，
    // 直接 %s 会按系统编码解释，中文就变成 Ea1%o... 这种乱码。
    NSString *desc = [NSString stringWithUTF8String:kFeat[f].desc] ?: @"";
    NSString *sub = [NSString stringWithFormat:@"%@%@", desc,
                     kFeat[f].risky ? @"（实验）" : @""];
    return SwitchRow(FName(f), sub, FeatOn(f), f, self, @selector(onFeat:));
}

- (UIView *)buildFuncPage {
    UIScrollView *sv = [UIScrollView new];
    sv.alwaysBounceVertical = YES;
    sv.translatesAutoresizingMaskIntoConstraints = NO;

    UIView *adCard = Card(@"广告与推广", @[
        [self swRow:FeatSplash],
        [self swRow:FeatInter],
        [self swRow:FeatReward],
        [self swRow:FeatRoomAd],
    ]);
    UIView *msgCard = Card(@"消息", @[
        [self swRow:FeatRecall],
        [self swRow:FeatRevoke],
    ]);
    UIView *roomCard = Card(@"房间视觉", @[
        [self swRow:FeatGift],
        [self swRow:FeatKeyword],
        [self swRow:FeatBarrage],
        ButtonRow(@"设置屏蔽关键词…", self, @selector(onEditKeywords)),
        ButtonRow(@"弹幕字号：默认 / 22 / 26 / 30", self, @selector(onBarrageFont)),
        ButtonRow(@"弹幕颜色：默认 / 白 / 黄 / 青 / 粉", self, @selector(onBarrageColor)),
    ]);
    UIView *globalCard = Card(@"全局", @[
        [self swRow:FeatBadge],
        [self swRow:FeatDark],
        [self swRow:FeatLight],
        [self swRow:FeatSpoof],
    ]);
    UIView *opsCard = Card(@"维护", @[
        ButtonRow(@"重新安装全部 hook", self, @selector(onRescan)),
        ButtonRow(@"探测类名（定位界面用）", self, @selector(onProbe)),
        ButtonRow(@"全部关闭（急停）", self, @selector(onAllOff)),
        ButtonRow(@"清空崩溃日志", self, @selector(onClearCrash)),
        ButtonRow(@"复制完整日志", self, @selector(onCopy)),
    ]);

    _stat = RowLabel(@"", 11.5, UIFontWeightRegular, [UIColor secondaryLabelColor]);
    _stat.numberOfLines = 0;
    UIView *statCard = Card(@"状态", @[_stat]);

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:
        @[adCard, msgCard, roomCard, globalCard, opsCard, statCard]];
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

    _chipBar = [UIScrollView new];
    _chipBar.showsHorizontalScrollIndicator = NO;
    _chipBar.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:_chipBar];

    UIStackView *row = [UIStackView new];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 8;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [_chipBar addSubview:row];

    NSMutableArray *items = [NSMutableArray array];
    for (NSInteger i = 0; i < ChCount; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:ChName((TTLogCh)i) forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
        b.tag = i;
        b.layer.cornerRadius = 12;
        b.layer.cornerCurve = kCACornerCurveContinuous;
        b.contentEdgeInsets = UIEdgeInsetsMake(4, 10, 4, 10);
        [b addTarget:self action:@selector(onChip:) forControlEvents:UIControlEventTouchUpInside];
        [items addObject:b];
        [_chips addObject:b];
    }
    for (UIButton *b in items) [row addArrangedSubview:b];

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
        [_chipBar.topAnchor constraintEqualToAnchor:v.topAnchor constant:4],
        [_chipBar.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:16],
        [_chipBar.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-16],
        [_chipBar.heightAnchor constraintEqualToConstant:32],

        [row.topAnchor constraintEqualToAnchor:_chipBar.topAnchor],
        [row.leadingAnchor constraintEqualToAnchor:_chipBar.leadingAnchor],
        [row.trailingAnchor constraintEqualToAnchor:_chipBar.trailingAnchor],
        [row.heightAnchor constraintEqualToAnchor:_chipBar.heightAnchor],

        [_tv.topAnchor constraintEqualToAnchor:_chipBar.bottomAnchor constant:8],
        [_tv.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:16],
        [_tv.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-16],
        [_tv.bottomAnchor constraintEqualToAnchor:v.bottomAnchor constant:-12],
    ]];
    [self updateChips];
    return v;
}

- (void)updateChips {
    for (UIButton *b in _chips) {
        BOOL on = ((TTLogCh)b.tag == _filter);
        b.backgroundColor = on ? BrandBlue() : [UIColor tertiarySystemGroupedBackgroundColor];
        [b setTitleColor:on ? [UIColor whiteColor] : [UIColor labelColor]
                forState:UIControlStateNormal];
    }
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

- (void)onChip:(UIButton *)b {
    _filter = (TTLogCh)b.tag;
    [self updateChips];
    [self refreshLogText];
}

- (void)refreshLogText {
    NSString *t = (_filter == ChCrash) ? CrashSection() : ChReport(_filter, 60);
    _tv.text = t ?: @"";
    _tv.contentOffset = CGPointZero;
}

- (void)onRefresh {
    [self refreshLogText];
    if (_stat) {
        NSMutableString *m = [NSMutableString string];
        [m appendFormat:@"已装 hook %lu · 跳过 %lu\n", (unsigned long)gHookOK, (unsigned long)gHookMiss];
        for (int i = 0; i < FeatCount; i++) {
            [m appendFormat:@"%@ %@(%lu)  ", FName((TTFeat)i),
                gFeat[i] ? @"开" : @"关", (unsigned long)gFeatHook[i]];
            if ((i % 2) == 1) [m appendString:@"\n"];
        }
        _stat.text = m;
    }
}

- (void)onFeat:(UISwitch *)s {
    TTFeat f = (TTFeat)s.tag;
    if (f < 0 || f >= FeatCount) return;
    BOOL on = s.isOn;

    // 深色 / 浅色 互斥
    if (f == FeatDark && on && FeatOn(FeatLight)) {
        FeatSet(FeatLight, NO);
    }
    if (f == FeatLight && on && FeatOn(FeatDark)) {
        FeatSet(FeatDark, NO);
    }

    FeatSet(f, on);
    TLog(kFeat[f].ch, @"%@ 切到 %@", FName(f), on ? @"开" : @"关");

    if (f == FeatDark || f == FeatLight) {
        ApplyTheme();
    }
    [self onRefresh];
}

- (void)onAllOff {
    for (int i = 0; i < FeatCount; i++) FeatSet((TTFeat)i, NO);
    ApplyTheme();
    TLog(ChCore, @"已全部关闭（急停）");
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)onEditKeywords {
    NSArray *cur = gKeywords ?: @[];
    UIAlertController *ac = [UIAlertController
        alertControllerWithTitle:@"屏蔽关键词"
                         message:@"用逗号分隔，含这些词的文本在本地显示为空"
                  preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = [cur componentsJoinedByString:@","];
        tf.placeholder = @"加微信,刷屏,代练";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) ws = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *a) {
        NSString *t = ac.textFields.firstObject.text ?: @"";
        NSArray *raw = [t componentsSeparatedByCharactersInSet:
                        [NSCharacterSet characterSetWithCharactersInString:@",，;；\n "]];
        NSMutableArray *m = [NSMutableArray array];
        for (NSString *s in raw) {
            NSString *x = [s stringByTrimmingCharactersInSet:
                           [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (x.length) [m addObject:x];
        }
        SaveKeywords(m);
        TLog(ChKeyword, @"词表更新为 %lu 个：%@", (unsigned long)m.count,
             [m componentsJoinedByString:@" / "]);
        [ws onRefresh];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)onBarrageFont {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    NSArray *seq = @[@0, @22, @26, @30];
    NSInteger v = [u integerForKey:@"ttvc_barr_font"];
    NSUInteger idx = [seq indexOfObject:@(v)];
    if (idx == NSNotFound) idx = 0;
    v = [seq[(idx + 1) % seq.count] integerValue];
    [u setInteger:v forKey:@"ttvc_barr_font"];
    [u synchronize];
    TLog(ChBarrage, @"弹幕字号 → %@", v > 0 ? [NSString stringWithFormat:@"%ld", (long)v] : @"默认");
    [self onRefresh];
}

- (void)onBarrageColor {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    NSInteger v = [u integerForKey:@"ttvc_barr_color"];
    v = (v + 1) % 5;
    [u setInteger:v forKey:@"ttvc_barr_color"];
    [u synchronize];
    NSArray *names = @[@"默认", @"白", @"黄", @"青", @"粉"];
    TLog(ChBarrage, @"弹幕颜色 → %@", names[v]);
    [self onRefresh];
}

- (void)onProbe {
    UIAlertController *ac = [UIAlertController
        alertControllerWithTitle:@"探测类名"
                         message:@"输入关键词，例如 Profile / Personal / Praise / Enter。结果写进「日志 → 安装」"
                  preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"Profile";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) ws = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"开始探测" style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *a) {
        NSString *kw = [ac.textFields.firstObject.text
                        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!kw.length) return;
        TLog(ChScan, @"开始探测「%@」…", kw);
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            (void)ProbeClasses(kw);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!ws) return;
                _filter = ChScan;
                [_seg setSelectedSegmentIndex:1];
                _pageFunc.hidden = YES;
                _pageLog.hidden = NO;
                [ws updateChips];
                [ws refreshLogText];
            });
        });
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)onRescan {
    gHookOK = gHookMiss = 0;
    for (int i = 0; i < FeatCount; i++) gFeatHook[i] = 0;
    if (gInstalled) [gInstalled removeAllObjects];
    TLog(ChScan, @"手动重新安装…");
    [self onRefresh];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        InstallAllHooks();
        dispatch_async(dispatch_get_main_queue(), ^{ [self onRefresh]; });
    });
}

- (void)onClearCrash {
    [[NSFileManager defaultManager] removeItemAtPath:CrashLogPath() error:NULL];
    gCrashFd = open(CrashLogPathC(), O_WRONLY | O_CREAT | O_APPEND, 0644);
    TLog(ChCrash, @"崩溃日志已清空");
    [self onRefresh];
}

- (void)onCopy {
    [UIPasteboard generalPasteboard].string = FullReport();
    TLog(ChCore, @"完整日志已复制到剪贴板");
}

- (void)onClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

#pragma mark - 面板手势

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
        TLog(ChCore, @"面板手势已挂在窗口 %@", NSStringFromClass([w class]));
    }
    ApplyTheme();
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
        if (!root) { TLog(ChCore, @"面板打开失败：没有 rootViewController"); return; }
        UINavigationController *nav =
            [[UINavigationController alloc] initWithRootViewController:[TTSPanelVC new]];
        nav.modalPresentationStyle = UIModalPresentationPageSheet;
        [root presentViewController:nav animated:YES completion:nil];
        TLog(ChCore, @"面板已打开");
    } @catch (NSException *e) {
        TLog(ChCore, @"面板打开异常 %@", e.reason);
    }
}

@end

#pragma mark - 入口

static const NSInteger kBuildNo = 14;

__attribute__((constructor)) static void TTVInit(void) {
    @autoreleasepool {
        gT0 = CFAbsoluteTimeGetCurrent();
        InstallCrashCatcher();
        FeatLoad();

        NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
        NSInteger build = [u integerForKey:@"ttvc_build"];
        if (build != kBuildNo) {
            [u setInteger:kBuildNo forKey:@"ttvc_build"];
            [u synchronize];
            TLog(ChCore, @"首次运行 v%ld，功能开关已载入", (long)kBuildNo);
        }

        Dl_info info;
        NSString *selfPath = @"?";
        if (dladdr((const void *)&TTVInit, &info) && info.dli_fname) {
            selfPath = [NSString stringWithUTF8String:info.dli_fname];
        }
        TLog(ChCore, @"模块已加载 v%ld：%@", (long)kBuildNo, selfPath);
        TLog(ChCore, @"宿主 %@ %@(%@)，系统 %@",
             [[NSBundle mainBundle] bundleIdentifier],
             [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"],
             [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"],
             [UIDevice currentDevice].systemVersion);

        NSMutableString *st = [NSMutableString string];
        for (int i = 0; i < FeatCount; i++)
            [st appendFormat:@"%@=%@ ", FName((TTFeat)i), gFeat[i] ? @"开" : @"关"];
        TLog(ChCore, @"开关状态：%@", st);
        TLog(ChCore, @"崩溃日志：%@", CrashLogPath());

        @try { InstallSpoof(); } @catch (NSException *e) { TLog(ChSpoof, @"安装异常 %@", e.reason); }

        BOOL suspect = CrashGuard();
        if (suspect) {
            TLog(ChCore, @"上次 25 秒内异常退出，本次先不装 hook，可去面板重新安装");
        } else {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                           dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                @try { InstallAllHooks(); }
                @catch (NSException *e) { TLog(ChScan, @"安装异常 %@", e.reason); }
            });
        }

        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil queue:[NSOperationQueue mainQueue]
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
                        object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            @try { [[TTSPanelHook shared] attach]; } @catch (NSException *e) {}
        }];
    }
}
