//
//  TTVoiceTweak.m — TT语音 6.90.0 增强模块 v16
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
    ChPost,       // 帖子数字
    ChProfile,    // 主页 / 等级
    ChStat,       // 礼物统计
    ChWelcome,    // 自动欢迎语
    ChEnterTip,   // 进场提示
    ChLook,       // 外观（会员 / 贵族 / 神秘人）
    ChDress,      // 装扮 / 特别关心 / 背景 / 气泡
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
        case ChPost:   return @"帖子";
        case ChProfile: return @"主页";
        case ChStat:   return @"礼物统计";
        case ChWelcome: return @"欢迎语";
        case ChEnterTip: return @"进场提示";
        case ChLook:   return @"外观";
        case ChDress:  return @"装扮";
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
        case ChLook:   return 40;
        case ChDress:  return 40;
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

static void TLogLockInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gLock = [NSObject new]; });
}

static void TLog(TTLogCh ch, NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    if (!body) return;
    NSString *line = [NSString stringWithFormat:@"%@ %@", TS(), body];

    TLogLockInit();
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
    TLogLockInit();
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
    FeatEnterHide,
    FeatWelcome,
    FeatGiftStat,
    FeatPostFake,
    FeatProfileFake,
    FeatDressFake,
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
    [FeatRoomAd] = {"ttvc_f_room_ad",   "房间推广",   "跳过房间广告配置处理",              NO,  NO,  ChRoomAd},
    [FeatRecall] = {"ttvc_f_recall",    "撤回留痕",   "只记录删除 / 撤回调用，不改行为",    YES, NO,  ChRecall},
    [FeatRevoke] = {"ttvc_f_revoke",    "防撤回",     "拦住删除调用，消息留在本地",        NO,  NO,  ChRevoke},
    [FeatGift]   = {"ttvc_f_gift",      "礼物动画",   "礼物照收，动画视图隐藏",            NO,  NO,  ChGift},
    [FeatBadge]  = {"ttvc_f_badge",     "红点清零",   "徽标数字强制写 0",                  NO,  NO,  ChBadge},
    [FeatKeyword] = {"ttvc_f_keyword",  "关键词屏蔽", "含关键词的文本在本地显示为空",      NO,  NO,  ChKeyword},
    [FeatBarrage] = {"ttvc_f_barrage",  "弹幕增强",   "改写弹幕字号与颜色",                NO,  NO,  ChBarrage},
    [FeatDark]   = {"ttvc_f_dark",      "强制深色",   "所有窗口切 Dark 外观",              NO,  NO,  ChTheme},
    [FeatLight]  = {"ttvc_f_light",     "强制浅色",   "所有窗口切 Light 外观",             NO,  NO,  ChTheme},
    [FeatSpoof]  = {"ttvc_f_spoof",     "版本伪装",   "Bundle 版本号改成目标值",           NO,  NO,  ChSpoof},
    [FeatEnterHide] = {"ttvc_f_enter_hide", "隐藏进场提示", "房间公屏不再显示谁进了房间",     NO,  NO,  ChEnterTip},
    [FeatWelcome]   = {"ttvc_f_welcome",    "自动欢迎语",   "有人进房时自动发一句欢迎",        NO,  NO,  ChWelcome},
    [FeatGiftStat]  = {"ttvc_f_gift_stat",  "礼物统计浮窗", "房间内悬浮显示礼物数与贡献榜",    NO,  NO,  ChStat},
    [FeatPostFake]  = {"ttvc_f_post_fake",  "帖子数字伪装", "点赞/分享/评论/浏览改成自定义数", NO,  NO,  ChPost},
    [FeatProfileFake] = {"ttvc_f_prof_fake", "主页数据伪装", "粉丝/关注/动态/获赞/等级/会员",   NO,  NO,  ChProfile},
    [FeatDressFake]   = {"ttvc_f_dress_fake", "装扮与关心",  "房间装扮/特别关心/聊天背景/气泡", NO,  NO,  ChDress},
};

static BOOL gFeat[FeatCount];
static void LookLoad(void);          // 外观配置重载（定义在「外观」段）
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
    LookLoad();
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

#pragma mark - 伪装数据

// 所有“数字/文本伪装”都走同一张表：面板上每一行读表渲染，hook 读表取值。
// 约定：数值 < 0 表示「不伪装，走原值」；文本为空表示「不伪装」。

typedef struct {
    const char *key;      // NSUserDefaults 键
    const char *title;    // 面板显示名
    NSInteger   def;      // 首次运行写入的默认值（-1 = 默认不伪装）
    BOOL        isText;   // YES 表示文本项
    TTFeat      feat;     // 属于哪个总开关
    const char *hint;     // 面板副标题
} FakeMeta;

static const FakeMeta kFake[] = {
    {"ttvc_fake_like",    "帖子点赞数",   0, NO,  FeatPostFake,    "本地显示，服务器不变"},
    {"ttvc_fake_share",   "帖子分享数",   0, NO,  FeatPostFake,    "本地显示，服务器不变"},
    {"ttvc_fake_comment", "帖子评论数",   0, NO,  FeatPostFake,    "本地显示，服务器不变"},
    {"ttvc_fake_view",    "帖子浏览数",   0, NO,  FeatPostFake,    "本地显示，服务器不变"},
    {"ttvc_fake_fans",    "粉丝数",       0, NO,  FeatProfileFake, "我的主页 / 个人卡"},
    {"ttvc_fake_follow",  "关注数",       0, NO,  FeatProfileFake, "我的主页 / 个人卡"},
    {"ttvc_fake_posts",   "动态数",       0, NO,  FeatProfileFake, "我的主页 / 个人卡"},
    {"ttvc_fake_likes",   "获赞数",       0, NO,  FeatProfileFake, "我的主页 / 个人卡"},
    {"ttvc_fake_visitors","看过我的人数", 0, NO,  FeatProfileFake, "「XX 人看过我」那个数字"},
    {"ttvc_fake_newvis",  "未读访客数",   0, NO,  FeatProfileFake, "没看过的那部分（新访客）"},
    {"ttvc_fake_level",   "成长等级",    100, NO,  FeatProfileFake, "默认已设为最高等级"},
    {"ttvc_fake_rich",    "财富等级",    100, NO,  FeatProfileFake, "默认已设为最高等级"},
    {"ttvc_fake_charm",   "魅力等级",    100, NO,  FeatProfileFake, "默认已设为最高等级"},
    {"ttvc_fake_vip",     "会员等级",      0, NO,  FeatProfileFake, "会员 / 贵族标识位"},
    {"ttvc_fake_msgcount","广场消息数",    0, NO,  FeatProfileFake, "右上角消息入口的数字，0 = 不伪装"},
    {"ttvc_fake_nick",    "昵称",          0, YES, FeatProfileFake, "留空 = 不改"},
    {"ttvc_fake_sign",    "个性签名",      0, YES, FeatProfileFake, "留空 = 不改"},
    {"ttvc_fake_id",      "TT号 / ID",     0, YES, FeatProfileFake, "主页显示的用户 ID，留空 = 不改"},
    {"ttvc_fake_dress",   "房间装扮 ID",  -1, NO,  FeatDressFake,   "填 1 以上生效，-1 = 不伪装"},
    {"ttvc_fake_care",    "特别关心",     -1, NO,  FeatDressFake,   "填 1 = 显示特别关心标识"},
    {"ttvc_fake_chatbg",  "聊天背景 ID",  -1, NO,  FeatDressFake,   "填 1 以上生效，-1 = 不伪装"},
    {"ttvc_fake_bubble",  "聊天气泡 ID",  -1, NO,  FeatDressFake,   "填 1 以上生效，-1 = 不伪装"},
};
static const int kFakeCount = (int)(sizeof(kFake) / sizeof(kFake[0]));

static NSString *FakeKey(int i) {
    if (i < 0 || i >= kFakeCount) return @"";
    return [NSString stringWithUTF8String:kFake[i].key];
}

static int FakeIdx(const char *key) {
    for (int i = 0; i < kFakeCount; i++) {
        if (strcmp(kFake[i].key, key) == 0) return i;
    }
    return -1;
}

static void FakeInitDefaults(void) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    NSInteger ver = [u integerForKey:@"ttvc_fake_ver"];
    for (int i = 0; i < kFakeCount; i++) {
        NSString *k = FakeKey(i);
        BOOL has = ([u objectForKey:k] != nil);
        if (kFake[i].isText) {
            if (!has) [u setObject:@"" forKey:k];
        } else if (!has || ver < 2) {
            // v16：数字默认值统一改成 0，方便直接往上改；旧版本残留的大数字一次性归零
            [u setObject:@(kFake[i].def) forKey:k];
        }
    }
    if (ver < 3) {
        // v17：账号等级默认最高（用户可在面板改回任意值）
        for (NSString *k in @[@"ttvc_fake_level", @"ttvc_fake_rich", @"ttvc_fake_charm"]) {
            if ([u objectForKey:k] == nil || [[u objectForKey:k] integerValue] == 0) {
                [u setObject:@(100) forKey:k];
            }
        }
        [u setInteger:3 forKey:@"ttvc_fake_ver"];
    }
    if (ver < 2) [u setInteger:2 forKey:@"ttvc_fake_ver"];
    [u synchronize];
}

static NSInteger FakeInt(NSString *key) {
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:key];
    if (!v) return -1;
    if (![v respondsToSelector:@selector(integerValue)]) return -1;
    return [v integerValue];
}

static void FakeSetInt(NSString *key, NSInteger v) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u setObject:@(v) forKey:key];
    [u synchronize];
    LookLoad();
}

static NSString *FakeStr(NSString *key) {
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:key];
    if (![v isKindOfClass:[NSString class]]) return nil;
    NSString *s = [(NSString *)v stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return s.length ? s : nil;
}

static void FakeSetStr(NSString *key, NSString *v) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u setObject:(v ?: @"") forKey:key];
    [u synchronize];
    LookLoad();
}

static void ApplyStatVisible(void);

/// 功能页「配置恢复」：只重置功能开关，不碰伪装数据
static void ResetFeatConfig(void) {
    for (int i = 0; i < FeatCount; i++) FeatSet((TTFeat)i, kFeat[i].defOn);
    TLog(ChCore, @"功能配置已恢复默认（伪装数据未动）");
}

/// 伪装页「配置恢复」：只重置伪装数据 + 外观数据，不碰功能开关
static void ResetFakeConfig(void) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    for (int i = 0; i < kFakeCount; i++) [u removeObjectForKey:FakeKey(i)];
    for (NSString *k in @[@"ttvc_look_member", @"ttvc_look_noble",
                          @"ttvc_look_noble_value", @"ttvc_look_noble_days",
                          @"ttvc_look_noble_bottom", @"ttvc_look_mystery",
                          @"ttvc_look_mystery_level", @"ttvc_look_chip", @"ttvc_look_card"]) {
        [u removeObjectForKey:k];
    }
    // 重置后等级按新默认（最高）写回
    [u setInteger:0 forKey:@"ttvc_fake_ver"];
    [u synchronize];
    FakeInitDefaults();
    LookLoad();
    TLog(ChCore, @"伪装配置已恢复默认（功能开关未动）");
}

#pragma mark - 安全取值（对面是 protobuf / Swift 对象，一律包 @try）

static id KVAny(id obj, NSArray<NSString *> *keys) {
    if (!obj) return nil;
    for (NSString *k in keys) {
        @try {
            id v = [obj valueForKey:k];
            if (v && ![v isKindOfClass:[NSNull class]]) return v;
        } @catch (NSException *e) {}
    }
    return nil;
}

static NSString *KVStr(id obj, NSArray<NSString *> *keys) {
    id v = KVAny(obj, keys);
    if ([v isKindOfClass:[NSString class]]) return (NSString *)v;
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v stringValue];
    return nil;
}

static NSInteger KVInt(id obj, NSArray<NSString *> *keys) {
    id v = KVAny(obj, keys);
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v integerValue];
    if ([v isKindOfClass:[NSString class]]) return [(NSString *)v integerValue];
    return 0;
}

#pragma mark - 只改本类自己实现的方法（绝不误改父类）

static BOOL OwnMethod(Class c, SEL sel, Method *out) {
    if (!c || !sel) return NO;
    unsigned int mc = 0;
    Method *ms = class_copyMethodList(c, &mc);
    BOOL found = NO;
    if (ms) {
        for (unsigned int i = 0; i < mc; i++) {
            if (method_getName(ms[i]) == sel) { if (out) *out = ms[i]; found = YES; break; }
        }
        free(ms);
    }
    return found;
}

// 安装线程专用：同一个 Method 只装一次，重复安装会自递归
static BOOL MethodTaken(Method m, NSString *tag) {
    if (!m) return YES;
    if (!gInstalled) gInstalled = [NSMutableSet set];
    NSValue *k = [NSValue valueWithPointer:(const void *)m];
    @synchronized (gInstalled) {
        if ([gInstalled containsObject:k]) return YES;
        [gInstalled addObject:k];
    }
    if (tag) TLog(ChScan, @"已装 %@", tag);
    return NO;
}

/// 数字伪装：把返回值改成表里的数字。key 对应的值 < 0 就走原实现。
static void InstallFakeU32(Class c, const char *selName, NSString *key, TTFeat feat) {
    if (!c || !selName) { gHookMiss++; return; }
    SEL sel = sel_registerName(selName);
    Method m = NULL;
    if (!OwnMethod(c, sel, &m)) { gHookMiss++; return; }

    NSString *cn = [NSString stringWithUTF8String:class_getName(c)] ?: @"?";
    NSString *sn = [NSString stringWithUTF8String:selName] ?: @"?";
    if (MethodTaken(m, [NSString stringWithFormat:@"-[%@ %@] → 数字伪装", cn, sn])) return;

    IMP orig = method_getImplementation(m);
    NSString *k = [key copy];
    unsigned int (^blk)(id) = ^unsigned int(id self) {
        if (FeatOn(feat)) {
            NSInteger v = FakeInt(k);
            if (v >= 0) return (unsigned int)v;
        }
        return ((unsigned int (*)(id, SEL))orig)(self, sel);
    };
    method_setImplementation(m, imp_implementationWithBlock(blk));
    gHookOK++;
    gFeatHook[feat]++;
}

/// 数字伪装（仅正数生效）：装扮 ID 这类 0 表示「未穿戴」，不能当成要覆盖的值
static void InstallFakeU32Pos(Class c, const char *selName, NSString *key, TTFeat feat) {
    if (!c || !selName) { gHookMiss++; return; }
    SEL sel = sel_registerName(selName);
    Method m = NULL;
    if (!OwnMethod(c, sel, &m)) { gHookMiss++; return; }

    NSString *cn = [NSString stringWithUTF8String:class_getName(c)] ?: @"?";
    NSString *sn = [NSString stringWithUTF8String:selName] ?: @"?";
    if (MethodTaken(m, [NSString stringWithFormat:@"-[%@ %@] → 装扮伪装", cn, sn])) return;

    IMP orig = method_getImplementation(m);
    NSString *k = [key copy];
    method_setImplementation(m, imp_implementationWithBlock(^unsigned int(id self) {
        if (FeatOn(feat)) {
            NSInteger v = FakeInt(k);
            if (v > 0) return (unsigned int)v;
        }
        return ((unsigned int (*)(id, SEL))orig)(self, sel);
    }));
    gHookOK++;
    gFeatHook[feat]++;
}

/// BOOL 伪装（带一个参数）
static void InstallFakeBoolArg(Class c, const char *selName, NSString *key, TTFeat feat) {
    if (!c || !selName) { gHookMiss++; return; }
    SEL sel = sel_registerName(selName);
    Method m = NULL;
    if (!OwnMethod(c, sel, &m)) { gHookMiss++; return; }

    NSString *cn = [NSString stringWithUTF8String:class_getName(c)] ?: @"?";
    NSString *sn = [NSString stringWithUTF8String:selName] ?: @"?";
    if (MethodTaken(m, [NSString stringWithFormat:@"-[%@ %@] → 状态伪装", cn, sn])) return;

    IMP orig = method_getImplementation(m);
    NSString *k = [key copy];
    method_setImplementation(m, imp_implementationWithBlock(^BOOL(id self, uint64_t a1) {
        if (FeatOn(feat) && FakeInt(k) > 0) return YES;
        return ((BOOL (*)(id, SEL, uint64_t))orig)(self, sel, a1);
    }));
    gHookOK++;
    gFeatHook[feat]++;
}

/// BOOL 伪装（无参）
static void InstallFakeBoolNoArg(Class c, const char *selName, NSString *key, TTFeat feat) {
    if (!c || !selName) { gHookMiss++; return; }
    SEL sel = sel_registerName(selName);
    Method m = NULL;
    if (!OwnMethod(c, sel, &m)) { gHookMiss++; return; }

    NSString *cn = [NSString stringWithUTF8String:class_getName(c)] ?: @"?";
    NSString *sn = [NSString stringWithUTF8String:selName] ?: @"?";
    if (MethodTaken(m, [NSString stringWithFormat:@"-[%@ %@] → 状态伪装", cn, sn])) return;

    IMP orig = method_getImplementation(m);
    NSString *k = [key copy];
    method_setImplementation(m, imp_implementationWithBlock(^BOOL(id self) {
        if (FeatOn(feat) && FakeInt(k) > 0) return YES;
        return ((BOOL (*)(id, SEL))orig)(self, sel);
    }));
    gHookOK++;
    gFeatHook[feat]++;
}

/// 文本伪装
static void InstallFakeStr(Class c, const char *selName, NSString *key, TTFeat feat) {
    if (!c || !selName) { gHookMiss++; return; }
    SEL sel = sel_registerName(selName);
    Method m = NULL;
    if (!OwnMethod(c, sel, &m)) { gHookMiss++; return; }

    NSString *cn = [NSString stringWithUTF8String:class_getName(c)] ?: @"?";
    NSString *sn = [NSString stringWithUTF8String:selName] ?: @"?";
    if (MethodTaken(m, [NSString stringWithFormat:@"-[%@ %@] → 文本伪装", cn, sn])) return;

    IMP orig = method_getImplementation(m);
    NSString *k = [key copy];
    NSString *(^blk)(id) = ^NSString *(id self) {
        if (FeatOn(feat)) {
            NSString *v = FakeStr(k);
            if (v.length) return v;
        }
        return ((NSString *(*)(id, SEL))orig)(self, sel);
    };
    method_setImplementation(m, imp_implementationWithBlock(blk));
    gHookOK++;
    gFeatHook[feat]++;
}

#pragma mark - 帖子 / 主页 伪装

static void InstallFakeHooks(void) {
    // 帖子：动态详情、个人主页的帖子列表、圈子话题、图文社交卡
    Class post = objc_getClass("TTUGCPostInfo");
    if (post) {
        InstallFakeU32(post, "attitudeCount", @"ttvc_fake_like",    FeatPostFake);
        InstallFakeU32(post, "shareCount",    @"ttvc_fake_share",   FeatPostFake);
        InstallFakeU32(post, "commentCount",  @"ttvc_fake_comment", FeatPostFake);
        InstallFakeU32(post, "viewCount",     @"ttvc_fake_view",    FeatPostFake);
    } else {
        gHookMiss++;
        TLog(ChPost, @"没有 TTUGCPostInfo，帖子伪装装不上");
    }

    Class player = objc_getClass("TTUGCPlayerPostInfo");
    if (player) {
        InstallFakeU32(player, "attitudeCount", @"ttvc_fake_like",    FeatPostFake);
        InstallFakeU32(player, "shareCount",    @"ttvc_fake_share",   FeatPostFake);
        InstallFakeU32(player, "commentCount",  @"ttvc_fake_comment", FeatPostFake);
    }

    Class topic = objc_getClass("TTCircleTopic");
    if (topic) {
        InstallFakeU32(topic, "likeCount",    @"ttvc_fake_like",    FeatPostFake);
        InstallFakeU32(topic, "commentCount", @"ttvc_fake_comment", FeatPostFake);
    }

    Class card = objc_getClass("FlashChatPhotoSocialCard");
    if (card) InstallFakeU32(card, "likeCount", @"ttvc_fake_like", FeatPostFake);

    // 我的主页 / 个人卡：粉丝、关注、动态、获赞、会员等级
    Class u = objc_getClass("TTUGCUserInfo");
    if (u) {
        InstallFakeU32(u, "followerCount",  @"ttvc_fake_fans",   FeatProfileFake);
        InstallFakeU32(u, "followingCount", @"ttvc_fake_follow", FeatProfileFake);
        InstallFakeU32(u, "postCount",      @"ttvc_fake_posts",  FeatProfileFake);
        InstallFakeU32(u, "likeCount",      @"ttvc_fake_likes",  FeatProfileFake);
        InstallFakeU32(u, "vipLevel",       @"ttvc_fake_vip",    FeatProfileFake);
        InstallFakeStr(u, "nickName",       @"ttvc_fake_nick",   FeatProfileFake);
        InstallFakeStr(u, "signature",      @"ttvc_fake_sign",   FeatProfileFake);
        // TT号 / ID：account 是唯一账号，displayAccount 是主页展示用的那个
        InstallFakeStr(u, "account",        @"ttvc_fake_id",     FeatProfileFake);
        InstallFakeStr(u, "displayAccount", @"ttvc_fake_id",     FeatProfileFake);
    } else {
        gHookMiss++;
        TLog(ChProfile, @"没有 TTUGCUserInfo，主页伪装装不上");
    }

    // 等级徽章：成长 / 财富 / 魅力
    Class g = objc_getClass("TTGrowInfo");
    if (g) {
        InstallFakeU32(g, "level",      @"ttvc_fake_level", FeatProfileFake);
        InstallFakeU32(g, "majorLevel", @"ttvc_fake_level", FeatProfileFake);
        InstallFakeU32(g, "richLevel",  @"ttvc_fake_rich",  FeatProfileFake);
        InstallFakeU32(g, "charmLevel", @"ttvc_fake_charm", FeatProfileFake);
    }

    Class g2 = objc_getClass("GrowInfoSync");
    if (g2) InstallFakeU32(g2, "level", @"ttvc_fake_level", FeatProfileFake);

    TLog(ChProfile, @"数字伪装：帖子 %lu 项 · 主页 %lu 项",
         (unsigned long)gFeatHook[FeatPostFake], (unsigned long)gFeatHook[FeatProfileFake]);
}

#pragma mark - 礼物统计 / 麦位贡献浮窗

static UIWindow *gPanelWin;
static UIView   *gStatView;
static UILabel  *gStatLabel;
static NSMutableDictionary<NSString *, NSNumber *> *gGiftByUser;
static NSUInteger gGiftCount;
static NSTimeInterval gGiftLast;

static UIWindow *KeyWin(void) {
    UIWindow *best = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.isHidden || w.alpha < 0.01) continue;
        if (w == gPanelWin) continue;
        if (!best || w.windowLevel >= best.windowLevel) best = w;
    }
    return best ?: [UIApplication sharedApplication].keyWindow;
}

// 用“窗口里的一个子视图”做浮窗，不用独立 UIWindow：
// 独立窗口一旦被系统改成全屏大小就会把整个房间的点击吞掉，子视图只在自己那块区域拦截。
@interface TTStatBall : UIView
@property (nonatomic, strong) UILabel *lab;
@end

@implementation TTStatBall

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = [UIColor clearColor];

    UILabel *l = [UILabel new];
    l.numberOfLines = 0;
    l.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightMedium];
    l.textColor = [UIColor whiteColor];
    l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.62];
    l.layer.cornerRadius = 10;
    l.layer.cornerCurve = kCACornerCurveContinuous;
    l.clipsToBounds = YES;
    l.text = @"礼物统计\n等待礼物…";
    l.frame = self.bounds;
    l.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self addSubview:l];
    self.lab = l;

    UIPanGestureRecognizer *pan =
        [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [self addGestureRecognizer:pan];
    return self;
}

- (void)onPan:(UIPanGestureRecognizer *)g {
    UIView *sup = self.superview;
    if (!sup) return;
    CGPoint t = [g translationInView:sup];
    CGPoint c = self.center;
    c.x += t.x;
    c.y += t.y;
    CGFloat hw = self.bounds.size.width / 2.0;
    CGFloat hh = self.bounds.size.height / 2.0;
    c.x = MAX(hw + 4, MIN(c.x, sup.bounds.size.width - hw - 4));
    c.y = MAX(hh + 44, MIN(c.y, sup.bounds.size.height - hh - 44));
    self.center = c;
    [g setTranslation:CGPointZero inView:sup];
}

@end

static void UpdateStatLabel(void) {
    if (!gStatLabel) return;
    NSMutableString *s = [NSMutableString stringWithFormat:@"礼物 %lu 件\n", (unsigned long)gGiftCount];
    NSArray *keys = [gGiftByUser keysSortedByValueUsingComparator:^NSComparisonResult(id a, id b) {
        return [(NSNumber *)b compare:(NSNumber *)a];
    }];
    NSUInteger n = keys.count < 3 ? keys.count : 3;
    for (NSUInteger i = 0; i < n; i++) {
        NSString *k = keys[i];
        [s appendFormat:@"%lu.%@ %@\n", (unsigned long)(i + 1), k, gGiftByUser[k]];
    }
    if (!keys.count) [s appendString:@"等待礼物…"];
    gStatLabel.text = s;
}

static void ShowStatWindow(BOOL on) {
    if (!on) {
        if (gStatView) { [gStatView removeFromSuperview]; gStatView = nil; gStatLabel = nil; }
        return;
    }
    UIWindow *w = KeyWin();
    if (!w) return;
    if (!gStatView) {
        CGRect b = [UIScreen mainScreen].bounds;
        TTStatBall *ball = [[TTStatBall alloc] initWithFrame:
                            CGRectMake(b.size.width - 174, 120, 162, 84)];
        gStatView = ball;
        gStatLabel = ball.lab;
    }
    if (gStatView.superview != w) [w addSubview:gStatView];
    [w bringSubviewToFront:gStatView];
    UpdateStatLabel();
}

static void ApplyStatVisible(void) {
    ShowStatWindow(FeatOn(FeatGiftStat));
}

static void GiftRecord(id animator) {
    if (!gGiftByUser) gGiftByUser = [NSMutableDictionary dictionary];

    id item = KVAny(animator, @[@"giftItem", @"giftInfo", @"item"]);
    id send = KVAny(animator, @[@"sendInfo", @"senderInfo", @"sendUserInfo"]);
    id params = KVAny(animator, @[@"params"]);

    NSString *who = KVStr(send, @[@"nickName", @"nickname", @"userName",
                                  @"senderNickName", @"name", @"displayName"]);
    if (!who.length) who = KVStr(params, @[@"nickName", @"nickname", @"sendName", @"userName"]);
    if (!who.length) who = KVStr(item, @[@"senderNickName", @"nickName"]);
    if (!who.length) who = @"房内用户";
    if (who.length > 8) who = [who substringToIndex:8];

    NSInteger price = KVInt(item, @[@"price", @"giftPrice", @"value", @"charmValue",
                                    @"money", @"ttbPrice", @"cost"]);
    if (price <= 0) price = KVInt(params, @[@"price", @"giftPrice", @"value"]);
    if (price <= 0) price = 1;

    NSInteger num = KVInt(send, @[@"num", @"count", @"giftNum", @"number"]);
    if (num <= 0) num = KVInt(params, @[@"num", @"count", @"giftNum"]);
    if (num <= 0) num = 1;
    if (num > 9999) num = 9999;

    long long add = (long long)price * (long long)num;
    gGiftCount += (NSUInteger)num;

    NSNumber *old = gGiftByUser[who];
    gGiftByUser[who] = @([old longLongValue] + add);

    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (now - gGiftLast < 0.25) return;
    gGiftLast = now;
    dispatch_async(dispatch_get_main_queue(), ^{
        // 房间可能换了窗口（进房会新开 window），把浮窗重新挂到当前 key window 顶层
        if (FeatOn(FeatGiftStat)) {
            UIWindow *kw = KeyWin();
            if (kw && gStatView.superview != kw) ShowStatWindow(YES);
            else if (gStatView.superview) [gStatView.superview bringSubviewToFront:gStatView];
        }
        UpdateStatLabel();
    });

    if (gGiftCount <= 6) {
        TLog(ChStat, @"礼物：%@ 价值 %lld（累计 %lu 件）", who, add, (unsigned long)gGiftCount);
    }
}

static void (*oGiftPlay)(id, SEL);
static void fakeGiftPlay(id self, SEL _cmd) {
    if (FeatOn(FeatGiftStat)) {
        @try { GiftRecord(self); } @catch (NSException *e) {}
    }
    if (FeatOn(FeatGift)) {
        @try { HideAnimView(self); } @catch (NSException *e) {}
    }
    if (oGiftPlay) {
        @try { oGiftPlay(self, _cmd); } @catch (NSException *e) {}
    }
}

static void InstallGiftStatHooks(void) {
    Class ga = objc_getClass("TTGiftAnimator");
    if (!ga) { gHookMiss++; TLog(ChGift, @"没有 TTGiftAnimator"); return; }
    SEL ps = sel_registerName("play");
    Method m = NULL;
    if (!OwnMethod(ga, ps, &m)) { gHookMiss++; TLog(ChGift, @"TTGiftAnimator 没有 play"); return; }
    if (MethodTaken(m, @"-[TTGiftAnimator play] → 礼物统计 + 隐藏动画")) return;
    oGiftPlay = (void *)method_getImplementation(m);
    method_setImplementation(m, (IMP)fakeGiftPlay);
    gHookOK++;
    gFeatHook[FeatGift]++;
    gFeatHook[FeatGiftStat]++;
}


#pragma mark - 外观：本地会员 / 贵族 / 神秘人

// 这一段的定位：所有「会员 / 贵族 / 神秘人」的标识、卡片、文案都只在本机渲染，
// 不伪造请求、不改服务端数据，因此不会产生「看起来开通了但一点就报错」的情况：
// 数字与文案是我们自己画的，图片是我们自己渲染的，状态位只覆盖本地 getter。

typedef NS_ENUM(NSInteger, TTMemberKind) {
    TTMemberOff = 0,
    TTMemberSuperPlayer,
    TTMemberSVIP,
    TTMemberYearSVIP
};

static NSString *const kLookNobleTitles[9] = {
    @"", @"少爵", @"男爵", @"子爵", @"伯爵", @"侯爵", @"公爵", @"亲王", @"国王"
};
#define kLookNobleTitleCount 9

static NSInteger gLookMember;        // 0 关 / 1 超级玩家 / 2 SVIP / 3 年费 SVIP
static NSInteger gLookNoble;         // 0 关 / 1..8 称号
static NSInteger gLookNobleValue;    // 贵族值
static NSInteger gLookNobleDays;     // 剩余天数
static NSString *gLookNobleBottom;   // 底部文案
static BOOL      gLookMystery;       // 神秘人身份
static NSInteger gLookMysteryLevel;  // 神秘人等级
static BOOL      gLookChip;          // 徽章浮层
static BOOL      gLookCard;          // 贵族卡浮层
static BOOL      gLookTextOn;        // 文本替换总闸（热路径用）
static NSInteger gFakeVisitors = -2; // 看过我的人数
static NSInteger gFakeNewVis = -2;   // 未读访客
static NSInteger gFakeMsgCount = -2; // 广场右上角消息数
static NSInteger gFakeDress = -2;    // 房间装扮
static NSInteger gFakeChatBg = -2;   // 聊天背景
static NSInteger gFakeBubble = -2;   // 聊天气泡
static NSInteger gFakeCare = -2;     // 特别关心
static NSString *gFakeID;            // TT号 / ID
static IMP gOrigImageNamed;          // 原始 +[UIImage imageNamed:]
static NSUInteger gLookTextHits;

static void LookSetInt(NSString *key, NSInteger v) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u setInteger:v forKey:key];
    [u synchronize];
}

static void LookSetStr(NSString *key, NSString *v) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u setObject:(v ?: @"") forKey:key];
    [u synchronize];
}

static void LookLoad(void) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    gLookMember = [u integerForKey:@"ttvc_look_member"];
    gLookNoble = [u integerForKey:@"ttvc_look_noble"];
    if (gLookNoble < 0 || gLookNoble >= kLookNobleTitleCount) gLookNoble = 0;
    gLookNobleValue = [u integerForKey:@"ttvc_look_noble_value"];
    gLookNobleDays = [u integerForKey:@"ttvc_look_noble_days"];
    NSString *b = [u stringForKey:@"ttvc_look_noble_bottom"];
    gLookNobleBottom = b.length ? b : @"已成为贵族";
    gLookMystery = [u boolForKey:@"ttvc_look_mystery"];
    gLookMysteryLevel = [u integerForKey:@"ttvc_look_mystery_level"];
    if (gLookMysteryLevel <= 0) gLookMysteryLevel = 1;
    gLookChip = [u boolForKey:@"ttvc_look_chip"];
    gLookCard = [u boolForKey:@"ttvc_look_card"];
    gFakeVisitors = FakeInt(@"ttvc_fake_visitors");
    gFakeNewVis = FakeInt(@"ttvc_fake_newvis");
    gFakeMsgCount = FakeInt(@"ttvc_fake_msgcount");
    gFakeDress = FakeInt(@"ttvc_fake_dress");
    gFakeChatBg = FakeInt(@"ttvc_fake_chatbg");
    gFakeBubble = FakeInt(@"ttvc_fake_bubble");
    gFakeCare = FakeInt(@"ttvc_fake_care");
    gFakeID = FakeStr(@"ttvc_fake_id");
    gLookTextOn = (gLookMember > 0) || (gLookNoble > 0) || gLookMystery || gLookChip || gLookCard
                  || (gFeat[FeatProfileFake] && (gFakeVisitors >= 0 || gFakeMsgCount >= 0 || gFakeID.length > 0))
                  || (gFeat[FeatDressFake]);
}

static NSString *LookNobleTitle(NSInteger lv) {
    if (lv <= 0 || lv >= kLookNobleTitleCount) return @"";
    return kLookNobleTitles[lv];
}

/// 本地渲染徽章：渐变底 + 皇冠（或面具）+ 文字，全部 Core Graphics 画出来
static UIImage *LookBadge(NSString *title, NSInteger style) {
    static NSMutableDictionary *cache;
    if (!cache) cache = [NSMutableDictionary dictionary];
    NSString *key = [NSString stringWithFormat:@"%ld|%@", (long)style, title];
    UIImage *hit = cache[key];
    if (hit) return hit;

    UIColor *c1 = nil, *c2 = nil;
    switch (style) {
        case 1: c1 = [UIColor colorWithRed:0.42 green:0.27 blue:0.92 alpha:1];
                c2 = [UIColor colorWithRed:0.16 green:0.62 blue:0.98 alpha:1]; break;
        case 2: c1 = [UIColor colorWithRed:1.00 green:0.79 blue:0.31 alpha:1];
                c2 = [UIColor colorWithRed:0.90 green:0.45 blue:0.09 alpha:1]; break;
        case 3: c1 = [UIColor colorWithRed:0.97 green:0.36 blue:0.26 alpha:1];
                c2 = [UIColor colorWithRed:1.00 green:0.76 blue:0.21 alpha:1]; break;
        case 4: c1 = [UIColor colorWithRed:0.24 green:0.21 blue:0.16 alpha:1];
                c2 = [UIColor colorWithRed:0.72 green:0.56 blue:0.22 alpha:1]; break;
        default: c1 = [UIColor colorWithRed:0.19 green:0.19 blue:0.24 alpha:1];
                 c2 = [UIColor colorWithRed:0.44 green:0.31 blue:0.64 alpha:1]; break;
    }

    CGSize sz = CGSizeMake(120, 40);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = NO;
    UIImage *img = [[[UIGraphicsImageRenderer alloc] initWithSize:sz format:fmt]
        imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        CGContextRef c = rc.CGContext;
        CGRect box = CGRectMake(1.5, 1.5, sz.width - 3, sz.height - 3);
        UIBezierPath *p = [UIBezierPath bezierPathWithRoundedRect:box
                                                         cornerRadius:(sz.height - 3) / 2.0];
        CGContextSaveGState(c);
        [p addClip];
        CGColorSpaceRef sp = CGColorSpaceCreateDeviceRGB();
        CGColorRef cols[2] = { c1.CGColor, c2.CGColor };
        CFArrayRef arr = CFArrayCreate(NULL, (const void **)cols, 2, &kCFTypeArrayCallBacks);
        CGGradientRef g = CGGradientCreateWithColors(sp, arr, NULL);
        CGContextDrawLinearGradient(c, g, CGPointMake(0, 0), CGPointMake(sz.width, sz.height), 0);
        CGGradientRelease(g);
        CFRelease(arr);
        CGColorSpaceRelease(sp);
        CGContextRestoreGState(c);

        [[UIColor colorWithWhite:1 alpha:0.45] setStroke];
        p.lineWidth = 1.2;
        [p stroke];

        CGFloat iconX = 9;
        if (style == 5) {
            [[UIColor colorWithWhite:1 alpha:0.93] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(iconX, 11, 22, 18)] fill];
            [[UIColor colorWithWhite:0 alpha:0.85] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(iconX + 5, 16, 4.5, 4.5)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(iconX + 13, 16, 4.5, 4.5)] fill];
        } else {
            UIBezierPath *cr = [UIBezierPath new];
            [cr moveToPoint:CGPointMake(iconX, 27)];
            [cr addLineToPoint:CGPointMake(iconX + 1.5, 13)];
            [cr addLineToPoint:CGPointMake(iconX + 6, 20)];
            [cr addLineToPoint:CGPointMake(iconX + 10.5, 11)];
            [cr addLineToPoint:CGPointMake(iconX + 15, 20)];
            [cr addLineToPoint:CGPointMake(iconX + 19.5, 13)];
            [cr addLineToPoint:CGPointMake(iconX + 21, 27)];
            [cr closePath];
            [[UIColor colorWithWhite:1 alpha:0.95] setFill];
            [cr fill];
        }

        NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
        ps.alignment = NSTextAlignmentCenter;
        CGFloat len = (CGFloat)title.length;
        CGFloat fs = len <= 2 ? 16.0 : (len <= 3 ? 13.5 : 11.0);
        NSDictionary *at = @{ NSFontAttributeName: [UIFont systemFontOfSize:fs weight:UIFontWeightHeavy],
                              NSForegroundColorAttributeName: [UIColor whiteColor],
                              NSParagraphStyleAttributeName: ps };
        [title drawInRect:CGRectMake(iconX + 24, (sz.height - fs - 5) / 2.0,
                                     sz.width - iconX - 24 - 9, fs + 5)
           withAttributes:at];
    }];
    if (img) cache[key] = img;
    return img;
}

/// 直接调用原始的 +[UIImage imageNamed:]，避开我们自己的替换钩子（否则会无限递归）
static UIImage *LookRealImage(NSString *name) {
    if (!name.length || !gOrigImageNamed) return nil;
    @try {
        return ((id (*)(id, SEL, NSString *))gOrigImageNamed)([UIImage class],
                                                              @selector(imageNamed:), name);
    } @catch (NSException *e) { return nil; }
}

// 全部用 TT 自己的图：超级玩家 ic_profile_superplayer_lv8，SVIP img_personal_info_vip_lv8_s，
// 贵族 noble_1..noble_9，神秘人 ic_mysterymen_medal。取不到才退回本地绘制。
static UIImage *LookMemberImage(void) {
    if (gLookMember <= 0) return nil;
    if (gLookMember == TTMemberSuperPlayer) {
        UIImage *i = LookRealImage(@"ic_profile_superplayer_lv8");
        return i ?: LookBadge(@"超级玩家", 1);
    }
    UIImage *i = LookRealImage(@"img_personal_info_vip_lv8_s");
    if (i) return i;
    return LookBadge((gLookMember == TTMemberYearSVIP ? @"年费SVIP" : @"SVIP"), 2);
}

static UIImage *LookNobleImage(void) {
    if (gLookNoble <= 0) return nil;
    UIImage *i = LookRealImage([NSString stringWithFormat:@"noble_%ld", (long)gLookNoble]);
    return i ?: LookBadge(LookNobleTitle(gLookNoble), 4);
}

static UIImage *LookMysteryImage(void) {
    if (!gLookMystery) return nil;
    UIImage *i = LookRealImage(@"ic_mysterymen_medal");
    return i ?: LookBadge(@"神秘人", 5);
}

/// 文本替换：只认非常具体的文案，避免误伤别的倒计时 / 数字
static NSString *LookRewriteText(NSString *text) {
    if (!gLookTextOn || text.length == 0 || text.length > 40) return text;
    if (gLookNoble > 0) {
        if ([text containsString:@"暂未成为贵族"] || [text containsString:@"还未成为贵族"] ||
            [text containsString:@"还不是贵族"] || [text containsString:@"未开通贵族"] ||
            ([text containsString:@"开通贵族"] && text.length <= 8)) {
            return gLookNobleBottom;
        }
        if ([text containsString:@"贵族值"]) {
            return [NSString stringWithFormat:@"贵族值 %ld", (long)gLookNobleValue];
        }
        if ([text containsString:@"剩余"] && [text containsString:@"天"] &&
            ![text containsString:@"秒"]) {
            return [NSString stringWithFormat:@"剩余 %ld 天", (long)gLookNobleDays];
        }
    }
    BOOL hasDigit = NO;
    for (NSUInteger k = 0; k < text.length && k < 14; k++) {
        unichar c = [text characterAtIndex:k];
        if (c >= '0' && c <= '9') { hasDigit = YES; break; }
    }

    // 广场右上角消息角标：TT 的未读数就是 "99+" 这种形态，只认「数字+加号」，不会误伤别的数字
    if (gFeat[FeatProfileFake] && gFakeMsgCount >= 0 && hasDigit &&
        [text hasSuffix:@"+"] && text.length <= 4) {
        BOOL pure = YES;
        for (NSUInteger k = 0; k + 1 < text.length; k++) {
            unichar c = [text characterAtIndex:k];
            if (c < '0' || c > '9') { pure = NO; break; }
        }
        if (pure) return [NSString stringWithFormat:@"%ld", (long)gFakeMsgCount];
    }

    if (gFeat[FeatProfileFake] && gFakeVisitors >= 0 &&
        ([text containsString:@"看过"] || ([text containsString:@"访客"] && hasDigit))) {
        NSInteger nv = (gFakeNewVis >= 0) ? gFakeNewVis : 0;
        if ([text containsString:@"新"] || [text containsString:@"未读"]) {
            return [NSString stringWithFormat:@"%ld 位新访客", (long)nv];
        }
        return [NSString stringWithFormat:@"%ld 人看过我", (long)gFakeVisitors];
    }
    if (gLookMystery && [text containsString:@"神秘人"] &&
        ([text containsString:@"未开启"] || [text containsString:@"未开通"])) {
        return @"神秘人已开启";
    }
    return text;
}

#pragma mark 徽章浮层 / 贵族卡

@interface TTLookBar : UIView
- (void)reload;
@end

@implementation TTLookBar {
    UIStackView *_row;
    UIView      *_card;
    UILabel     *_t1, *_t2, *_t3, *_t4;
}

- (UILabel *)lab:(CGRect)f size:(CGFloat)sz weight:(UIFontWeight)w color:(UIColor *)c {
    UILabel *l = [[UILabel alloc] initWithFrame:f];
    l.font = [UIFont systemFontOfSize:sz weight:w];
    l.textColor = c;
    l.numberOfLines = 1;
    return l;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = [UIColor clearColor];

    _row = [[UIStackView alloc] initWithFrame:CGRectMake(0, 0, frame.size.width, 24)];
    _row.axis = UILayoutConstraintAxisHorizontal;
    _row.spacing = 4;
    _row.alignment = UIStackViewAlignmentCenter;
    [self addSubview:_row];

    _card = [[UIView alloc] initWithFrame:CGRectMake(0, 28, frame.size.width, 90)];
    _card.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.84];
    _card.layer.cornerRadius = 12;
    _card.layer.cornerCurve = kCACornerCurveContinuous;
    [self addSubview:_card];

    CGFloat w = frame.size.width;
    _t1 = [self lab:CGRectMake(10, 8, w - 20, 15) size:10.5 weight:UIFontWeightSemibold
             color:[UIColor colorWithWhite:1 alpha:0.62]];
    _t2 = [self lab:CGRectMake(10, 25, w - 20, 17) size:13 weight:UIFontWeightBold
             color:[UIColor whiteColor]];
    _t3 = [self lab:CGRectMake(10, 44, w - 20, 15) size:11.5 weight:UIFontWeightRegular
             color:[UIColor colorWithWhite:1 alpha:0.82]];
    _t4 = [self lab:CGRectMake(10, 62, w - 20, 16) size:11.5 weight:UIFontWeightSemibold
             color:[UIColor colorWithRed:1 green:0.84 blue:0.45 alpha:1]];
    for (UILabel *l in @[_t1, _t2, _t3, _t4]) [_card addSubview:l];

    UIPanGestureRecognizer *pan =
        [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [self addGestureRecognizer:pan];
    return self;
}

- (void)onPan:(UIPanGestureRecognizer *)g {
    UIView *sup = self.superview;
    if (!sup) return;
    CGPoint t = [g translationInView:sup];
    CGPoint c = self.center;
    c.x += t.x;
    c.y += t.y;
    CGFloat hw = self.bounds.size.width / 2.0;
    c.x = MAX(hw + 4, MIN(c.x, sup.bounds.size.width - hw - 4));
    c.y = MAX(self.bounds.size.height / 2.0 + 44, MIN(c.y, sup.bounds.size.height - 60));
    self.center = c;
    [g setTranslation:CGPointZero inView:sup];
}

- (void)reload {
    for (UIView *v in [_row.arrangedSubviews copy]) {
        [_row removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    NSMutableArray<NSArray *> *items = [NSMutableArray array];
    UIImage *mi = LookMemberImage();
    if (mi) [items addObject:@[mi, @72]];
    UIImage *ni = LookNobleImage();
    if (ni) [items addObject:@[ni, @64]];
    UIImage *yi = LookMysteryImage();
    if (yi) [items addObject:@[yi, @64]];
    for (NSArray *pair in items) {
        UIImageView *iv = [[UIImageView alloc] initWithImage:pair[0]];
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.frame = CGRectMake(0, 0, [pair[1] doubleValue], 24);
        [iv.widthAnchor constraintEqualToConstant:[pair[1] doubleValue]].active = YES;
        [iv.heightAnchor constraintEqualToConstant:24].active = YES;
        [_row addArrangedSubview:iv];
    }
    _row.hidden = (items.count == 0);

    BOOL cardOn = gLookCard && (gLookNoble > 0 || gLookMember > 0 || gLookMystery);
    _card.hidden = !cardOn;
    if (cardOn) {
        _t1.text = gLookNoble > 0 ? [@"贵族 · " stringByAppendingString:LookNobleTitle(gLookNoble)]
                                  : @"贵族特权";
        _t2.text = [NSString stringWithFormat:@"贵族值 %ld", (long)gLookNobleValue];
        _t3.text = [NSString stringWithFormat:@"剩余 %ld 天", (long)gLookNobleDays];
        _t4.text = gLookNobleBottom;
        _t2.hidden = (gLookNoble <= 0);
        _t3.hidden = (gLookNoble <= 0);
        _t4.hidden = (gLookNoble <= 0);
    }

    CGFloat h = (cardOn ? (28 + 90) : (items.count ? 24 : 0));
    CGRect f = self.frame;
    f.size.height = h;
    self.frame = f;
}

@end

static TTLookBar *gLookBar;

static void ShowLookView(BOOL on) {
    LookLoad();
    if (!on) {
        if (gLookBar) { [gLookBar removeFromSuperview]; gLookBar = nil; }
        return;
    }
    UIWindow *w = KeyWin();
    if (!w) return;
    if (!gLookBar) gLookBar = [[TTLookBar alloc] initWithFrame:CGRectMake(14, 92, 196, 24)];
    if (gLookBar.superview != w) [w addSubview:gLookBar];
    [w bringSubviewToFront:gLookBar];
    [gLookBar reload];
}

static void ApplyLookVisible(void) {
    ShowLookView(gLookChip || gLookCard);
}

#pragma mark 外观 hook：图片替换 + 状态位

static NSUInteger gImgSwapHits;

static id TTVImageNamed(id self, SEL _cmd, NSString *name) {
    // 这里不是「用自己画的图盖掉 TT 的图」，而是把 TT 的图标名换成 TT 自己的另一张图：
    // 未开通 → 已开通、低等级 → 目标等级。这样主页、房间、公屏上原本该显示图标的位置
    // 会显示真正的会员/贵族图标，尺寸与样式跟原生完全一致。
    if (gLookTextOn && name.length && name.length < 64) {
        NSString *n = [name lowercaseString];
        NSString *target = nil;

        if (gLookMember >= 1 &&
            ([n containsString:@"superplayer"] || [n containsString:@"super_player"])) {
            target = (gLookMember == TTMemberSuperPlayer) ? @"ic_profile_superplayer_lv8"
                                                          : @"img_personal_info_vip_lv8_s";
        } else if (gLookMember >= 2 && [n containsString:@"vip_lv"]) {
            target = @"img_personal_info_vip_lv8_s";
        } else if (gLookNoble > 0 && [n containsString:@"noble"]) {
            NSInteger lv = gLookNoble > 9 ? 9 : gLookNoble;
            target = [n containsString:@"big_noble"]
                        ? [NSString stringWithFormat:@"big_noble_%ld", (long)lv]
                        : [NSString stringWithFormat:@"noble_%ld", (long)lv];
        } else if (gLookMystery && [n containsString:@"mystery"] && [n containsString:@"no"]) {
            target = @"ic_mysterymen_medal";
        }

        if (target.length && ![target.lowercaseString isEqualToString:n]) {
            UIImage *img = LookRealImage(target);
            if (img) {
                gImgSwapHits++;
                if (gImgSwapHits <= 16) TLog(ChLook, @"图标 %@ → %@", name, target);
                return img;
            }
        }
    }
    return ((id (*)(id, SEL, NSString *))gOrigImageNamed)(self, _cmd, name);
}

static void InstallFakeBool(Class c, const char *selName, BOOL (^want)(void)) {
    if (!c || !selName) { gHookMiss++; return; }
    SEL sel = sel_registerName(selName);
    Method m = NULL;
    if (!OwnMethod(c, sel, &m)) { gHookMiss++; return; }
    NSString *tag = [NSString stringWithFormat:@"-[%@ %s] → 状态伪装",
                     [NSString stringWithUTF8String:class_getName(c)], selName];
    if (MethodTaken(m, tag)) return;
    IMP orig = method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^BOOL(id self) {
        if (want && want()) return YES;
        return ((BOOL (*)(id, SEL))orig)(self, sel);
    }));
    gHookOK++;
}

static void InstallFakeU64(Class c, const char *selName, uint64_t (^want)(void)) {
    if (!c || !selName) { gHookMiss++; return; }
    SEL sel = sel_registerName(selName);
    Method m = NULL;
    if (!OwnMethod(c, sel, &m)) { gHookMiss++; return; }
    NSString *tag = [NSString stringWithFormat:@"-[%@ %s] → 数值伪装",
                     [NSString stringWithUTF8String:class_getName(c)], selName];
    if (MethodTaken(m, tag)) return;
    IMP orig = method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^uint64_t(id self) {
        uint64_t v = want ? want() : 0;
        if (v) return v;
        return ((uint64_t (*)(id, SEL))orig)(self, sel);
    }));
    gHookOK++;
}

static void InstallLookHooks(void) {
    LookLoad();

    // 会员 / 超级玩家：状态位
    Class lv = objc_getClass("TTSuperPlayerLevel");
    if (lv) {
        InstallFakeBool(lv, "isSvip", ^BOOL {
            return gLookMember == TTMemberSVIP || gLookMember == TTMemberYearSVIP;
        });
        InstallFakeBool(lv, "isSuperPlayer", ^BOOL { return gLookMember >= 1; });
        InstallFakeBool(lv, "isYearMember", ^BOOL { return gLookMember == TTMemberYearSVIP; });
        InstallFakeU64(lv, "spLevel", ^uint64_t { return gLookMember >= 1 ? 9 : 0; });
    } else gHookMiss++;

    Class sp = objc_getClass("TTSuperPlayer");
    if (sp) {
        InstallFakeBool(sp, "isSuperPlayerActive", ^BOOL { return gLookMember >= 1; });
        InstallFakeBool(sp, "isYearMembership", ^BOOL { return gLookMember == TTMemberYearSVIP; });
        InstallFakeU64(sp, "getVipStatus", ^uint64_t { return gLookMember >= 1 ? 1 : 0; });
        InstallFakeU64(sp, "getLevel", ^uint64_t { return gLookMember >= 1 ? 9 : 0; });
        InstallFakeU64(sp, "getEntryStatus", ^uint64_t { return gLookMember >= 1 ? 1 : 0; });
    }

    // 贵族：等级 / 贵族值 / 可见
    Class ni = objc_getClass("TTNobilityInfo");
    if (ni) {
        InstallFakeU64(ni, "level", ^uint64_t { return gLookNoble > 0 ? (uint64_t)gLookNoble : 0; });
        InstallFakeU64(ni, "value", ^uint64_t { return gLookNoble > 0 ? (uint64_t)gLookNobleValue : 0; });
        InstallFakeU64(ni, "keepValue", ^uint64_t { return gLookNoble > 0 ? (uint64_t)gLookNobleValue : 0; });
        InstallFakeBool(ni, "visible", ^BOOL { return gLookNoble > 0; });
    }

    // 神秘人：身份 / 权限 / 到期时间
    Class mi = objc_getClass("TTMysteryInfo");
    if (mi) {
        InstallFakeBool(mi, "isMystery", ^BOOL { return gLookMystery; });
        InstallFakeBool(mi, "isMysteryOpen", ^BOOL { return gLookMystery; });
    }
    Class mp = objc_getClass("TTMysteryPermissionInfo");
    if (mp) {
        InstallFakeU64(mp, "status", ^uint64_t { return gLookMystery ? 1 : 0; });
        InstallFakeU64(mp, "isOpen", ^uint64_t { return gLookMystery ? 1 : 0; });
        InstallFakeU64(mp, "expireTime", ^uint64_t {
            if (!gLookMystery) return 0;
            NSTimeInterval t = [[NSDate date] timeIntervalSince1970] + gLookNobleDays * 86400.0;
            return (uint64_t)t;
        });
    }

    // 图标按名替换（SVIP / 超级玩家 / 贵族 / 神秘人）
    Class img = objc_getClass("UIImage");
    Method m = img ? class_getClassMethod(img, @selector(imageNamed:)) : NULL;
    if (m) {
        gOrigImageNamed = (IMP)method_getImplementation(m);
        method_setImplementation(m, (IMP)TTVImageNamed);
        gHookOK++;
    } else gHookMiss++;

    TLog(ChLook, @"外观 hook：会员=%@ 贵族=%@ 神秘人=%@ 浮层=%@",
         gLookMember == 0 ? @"关" : (gLookMember == 1 ? @"超级玩家" :
                                    (gLookMember == 2 ? @"SVIP" : @"年费SVIP")),
         gLookNoble > 0 ? LookNobleTitle(gLookNoble) : @"关",
         gLookMystery ? @"开" : @"关",
         gLookChip ? @"开" : @"关");
}

#pragma mark - 主页对象兜底

// 非会员 / 非贵族的账号，TT 根本不会创建 nobilityInfo、growInfo 对象，
// 这样主页连“等级”“贵族”这两块都不会渲染 —— 光覆盖 getter 是没用的。
// 这两个兜底只在原对象为 nil 时构造一个最小可用的，让主页真的显示出等级和贵族入口。
static id LookMakeNobleInfo(void) {
    Class ni = objc_getClass("TTNobilityInfo");
    if (!ni) return nil;
    @try {
        id o = [[ni alloc] init];
        [o setValue:@((unsigned int)gLookNoble) forKey:@"level"];
        [o setValue:@((unsigned long long)gLookNobleValue) forKey:@"value"];
        [o setValue:@((unsigned long long)gLookNobleValue) forKey:@"keepValue"];
        [o setValue:@(YES) forKey:@"visible"];
        return o;
    } @catch (NSException *e) { return nil; }
}

static id LookMakeGrowInfo(void) {
    Class gi = objc_getClass("TTGrowInfo");
    if (!gi) return nil;
    @try {
        id o = [[gi alloc] init];
        NSInteger lv = FakeInt(@"ttvc_fake_level");
        if (lv < 0) lv = 100;
        [o setValue:@((unsigned int)lv) forKey:@"level"];
        [o setValue:@((unsigned int)lv) forKey:@"majorLevel"];
        NSInteger rich = FakeInt(@"ttvc_fake_rich");
        if (rich < 0) rich = lv;
        [o setValue:@((unsigned int)rich) forKey:@"richLevel"];
        NSInteger charm = FakeInt(@"ttvc_fake_charm");
        if (charm < 0) charm = lv;
        [o setValue:@((unsigned int)charm) forKey:@"charmLevel"];
        return o;
    } @catch (NSException *e) { return nil; }
}

static void InstallProfileFallback(void) {
    Class u = objc_getClass("TTUGCUserInfo");
    if (!u) { gHookMiss++; return; }

    SEL nsel = sel_registerName("nobilityInfo");
    Method nm = NULL;
    if (OwnMethod(u, nsel, &nm) && !MethodTaken(nm, @"-[TTUGCUserInfo nobilityInfo] → 贵族兜底")) {
        IMP orig = method_getImplementation(nm);
        method_setImplementation(nm, imp_implementationWithBlock(^id(id self) {
            id v = ((id (*)(id, SEL))orig)(self, nsel);
            if (v) return v;
            if (!FeatOn(FeatProfileFake) || gLookNoble <= 0) return nil;
            static id cached;
            if (!cached) cached = LookMakeNobleInfo();
            return cached;
        }));
        gHookOK++;
        gFeatHook[FeatProfileFake]++;
    }

    SEL gsel = sel_registerName("growInfo");
    Method gm = NULL;
    if (OwnMethod(u, gsel, &gm) && !MethodTaken(gm, @"-[TTUGCUserInfo growInfo] → 等级兜底")) {
        IMP orig = method_getImplementation(gm);
        method_setImplementation(gm, imp_implementationWithBlock(^id(id self) {
            id v = ((id (*)(id, SEL))orig)(self, gsel);
            if (v) return v;
            if (!FeatOn(FeatProfileFake)) return nil;
            static id cached;
            if (!cached) cached = LookMakeGrowInfo();
            return cached;
        }));
        gHookOK++;
        gFeatHook[FeatProfileFake]++;
    }
}

#pragma mark - 进场提示 / 自动欢迎语

static void (*oEnterInput)(id, SEL, id, BOOL);
static void (*oEnterRelay)(id, SEL, id);
static void (*oEnterImmediate)(id, SEL, id, BOOL);
static NSTimeInterval gLastWelcome;
static NSUInteger gWelcomeSent;

static UIViewController *TopVC(void) {
    UIWindow *w = KeyWin();
    UIViewController *r = w.rootViewController;
    while (r.presentedViewController) r = r.presentedViewController;
    return r;
}

static UIViewController *FindRoomVC(void) {
    NSMutableArray *q = [NSMutableArray array];
    UIViewController *root = TopVC();
    if (root) [q addObject:root];
    SEL sp = NSSelectorFromString(@"sendPressed");
    SEL ip = NSSelectorFromString(@"inputTextView");
    NSUInteger guard = 0;
    while (q.count && guard++ < 400) {
        UIViewController *v = q.firstObject;
        [q removeObjectAtIndex:0];
        if ([v respondsToSelector:sp] && [v respondsToSelector:ip]) return v;
        for (UIViewController *c in v.childViewControllers) [q addObject:c];
        if (v.presentedViewController) [q addObject:v.presentedViewController];
    }
    return nil;
}

static void SendWelcome(NSString *name) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    NSString *tpl = [u stringForKey:@"ttvc_welcome_text"];
    if (![tpl isKindOfClass:[NSString class]] || !tpl.length) {
        tpl = @"欢迎 {name} 进入直播间，玩得开心～";
    }
    NSString *text = [tpl stringByReplacingOccurrencesOfString:@"{name}"
                                                   withString:(name.length ? name : @"新朋友")];
    if (text.length > 60) text = [text substringToIndex:60];

    UIViewController *vc = FindRoomVC();
    if (!vc) { TLog(ChWelcome, @"没找到房间控制器，欢迎语发不出去"); return; }

    UITextView *tv = nil;
    @try {
        id v = [vc valueForKey:@"inputTextView"];
        if ([v isKindOfClass:[UITextView class]]) tv = (UITextView *)v;
    } @catch (NSException *e) {}

    if (!tv) { TLog(ChWelcome, @"房间输入框取不到，欢迎语发不出去"); return; }

    tv.text = text;
    SEL sp = NSSelectorFromString(@"sendPressed");
    if (![vc respondsToSelector:sp]) { TLog(ChWelcome, @"sendPressed 不可用"); return; }
    @try {
        ((void (*)(id, SEL))objc_msgSend)(vc, sp);
        gWelcomeSent++;
        TLog(ChWelcome, @"已发送欢迎语 #%lu → %@", (unsigned long)gWelcomeSent, text);
    } @catch (NSException *e) {
        TLog(ChWelcome, @"发送异常 %@", e.reason);
    }
}

static void WelcomeMaybe(id msg) {
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (now - gLastWelcome < 6.0) return;
    if (gWelcomeSent >= 30) return;
    NSString *name = KVStr(msg, @[@"nickName", @"nickname", @"userName",
                                  @"senderNickName", @"name", @"displayName"]);
    if (!name.length) {
        id info = KVAny(msg, @[@"userInfo", @"sender", @"sendUserInfo", @"user"]);
        name = KVStr(info, @[@"nickName", @"nickname", @"name", @"displayName"]);
    }
    gLastWelcome = now;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ @try { SendWelcome(name); } @catch (NSException *e) {} });
}

static void fakeEnterInput(id self, SEL _cmd, id msg, BOOL show) {
    if (FeatOn(FeatWelcome)) @try { WelcomeMaybe(msg); } @catch (NSException *e) {}
    if (FeatOn(FeatEnterHide)) {
        if (oEnterInput) { @try { oEnterInput(self, _cmd, msg, NO); } @catch (NSException *e) {} }
        TLog(ChEnterTip, @"已隐藏进场提示（%s）", "input");
        return;
    }
    if (oEnterInput) { @try { oEnterInput(self, _cmd, msg, show); } @catch (NSException *e) {} }
}

static void fakeEnterRelay(id self, SEL _cmd, id msg) {
    if (FeatOn(FeatWelcome)) @try { WelcomeMaybe(msg); } @catch (NSException *e) {}
    if (FeatOn(FeatEnterHide)) {
        TLog(ChEnterTip, @"已拦下进场消息（relay）");
        return;
    }
    if (oEnterRelay) { @try { oEnterRelay(self, _cmd, msg); } @catch (NSException *e) {} }
}

static void fakeEnterImmediate(id self, SEL _cmd, id msg, BOOL community) {
    if (FeatOn(FeatEnterHide)) return;
    if (oEnterImmediate) { @try { oEnterImmediate(self, _cmd, msg, community); } @catch (NSException *e) {} }
}

static void InstallEnterHooks(void) {
    Class c = objc_getClass("EnterRoomMsgRelayControl");
    if (!c) { gHookMiss += 3; TLog(ChEnterTip, @"没有 EnterRoomMsgRelayControl"); return; }

    SEL s1 = sel_registerName("inputEnterRoomMsgRelayMessage:isShowOnMicButton:");
    Method m1 = NULL;
    if (OwnMethod(c, s1, &m1) && !MethodTaken(m1, @"-[EnterRoomMsgRelayControl inputEnterRoomMsgRelayMessage:] → 进场/欢迎")) {
        oEnterInput = (void *)method_getImplementation(m1);
        method_setImplementation(m1, (IMP)fakeEnterInput);
        gHookOK++; gFeatHook[FeatEnterHide]++; gFeatHook[FeatWelcome]++;
    }

    SEL s2 = sel_registerName("onChannelMsgEnterRoomRelay:");
    Method m2 = NULL;
    if (OwnMethod(c, s2, &m2) && !MethodTaken(m2, @"-[EnterRoomMsgRelayControl onChannelMsgEnterRoomRelay:] → 进场隐藏")) {
        oEnterRelay = (void *)method_getImplementation(m2);
        method_setImplementation(m2, (IMP)fakeEnterRelay);
        gHookOK++; gFeatHook[FeatEnterHide]++;
    }

    SEL s3 = sel_registerName("_relayMessageImmediately:isCommunityRoom:");
    Method m3 = NULL;
    if (OwnMethod(c, s3, &m3) && !MethodTaken(m3, @"-[EnterRoomMsgRelayControl _relayMessageImmediately:] → 进场隐藏")) {
        oEnterImmediate = (void *)method_getImplementation(m3);
        method_setImplementation(m3, (IMP)fakeEnterImmediate);
        gHookOK++; gFeatHook[FeatEnterHide]++;
    }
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
    static const char *sels[] = {"playForMp4", "playForLottie", "playForDefault"};
    for (size_t i = 0; i < sizeof(sels) / sizeof(sels[0]); i++) {
        HookMethod(ga, sel_registerName(sels[i]), NO, FeatGift, NO, "gift-anim");
    }
}

static void (*gOrigBadgeSet)(id, SEL, long long, id);

static BOOL BadgeKeyIsMessage(id key) {
    NSString *k = nil;
    @try {
        k = [key isKindOfClass:[NSString class]] ? (NSString *)key : [key description];
    } @catch (NSException *e) { return NO; }
    if (!k.length) return NO;
    NSString *l = [k lowercaseString];
    return [l containsString:@"msg"] || [l containsString:@"message"] ||
           [l containsString:@"unread"] || [l containsString:@"im"] ||
           [l containsString:@"chat"] || [l containsString:@"notice"];
}

static void TTVBadgeSet(id self, SEL _cmd, long long num, id key) {
    // 广场右上角的消息数：自定义值优先
    if (FeatOn(FeatProfileFake) && gFakeMsgCount >= 0 && BadgeKeyIsMessage(key)) {
        if (gOrigBadgeSet) gOrigBadgeSet(self, _cmd, (long long)gFakeMsgCount, key);
        static NSUInteger msgSwap;
        if (msgSwap++ < 12) {
            TLog(ChBadge, @"消息数 → %ld（key=%@）", (long)gFakeMsgCount, key);
        }
        return;
    }
    if (FeatOn(FeatBadge)) {
        if (gOrigBadgeSet) gOrigBadgeSet(self, _cmd, 0, key);
        return;
    }
    if (gOrigBadgeSet) gOrigBadgeSet(self, _cmd, num, key);
}

static void InstallBadgeHooks(void) {
    Class bc = objc_getClass("TTBadgeCenter");
    SEL bsel = sel_registerName("setBadgeNumber:forKey:");
    Method bm = NULL;
    if (bc && OwnMethod(bc, bsel, &bm) && !MethodTaken(bm, @"-[TTBadgeCenter setBadgeNumber:forKey:] → 红点/消息数")) {
        gOrigBadgeSet = (void (*)(id, SEL, long long, id))method_getImplementation(bm);
        method_setImplementation(bm, (IMP)TTVBadgeSet);
        gHookOK++;
        gFeatHook[FeatBadge]++;
    } else if (!bc) gHookMiss++;

    // 第二层：节点级清零，防止某个入口绕过 Center 直接写节点
    Class node = objc_getClass("TTBadgeNode");
    HookMethod(node, sel_registerName("setBadgeNumber:"), NO, FeatBadge, YES, "badge-node");
    HookMethod(node, sel_registerName("setTotalNumber:"), NO, FeatBadge, YES, "badge-node");
    HookMethod(node, sel_registerName("refreshTotalNumber"), NO, FeatBadge, YES, "badge-node");

    // 第三层：底部 Tab 角标 + 应用图标角标
    HookMethod([UITabBarItem class], @selector(setBadgeValue:), NO, FeatBadge, YES, "tabbar-badge");
    HookMethod([UIApplication class], @selector(setApplicationIconBadgeNumber:),
               NO, FeatBadge, YES, "appicon-badge");
}

static void InstallRoomAdHooks(void) {
    Class msg = objc_getClass("TTChannelWatchLiveAdvConfigMsg");
    HookMethod(msg, sel_registerName("preDeal"), NO, FeatRoomAd, YES, "room-ad");
}

#pragma mark - 关键词屏蔽

static NSArray<NSString *> *gKeywords;
static NSUInteger gKeywordsCount;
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
    gKeywordsCount = gKeywords.count;
}

static void SaveKeywords(NSArray<NSString *> *list) {
    [[NSUserDefaults standardUserDefaults] setObject:(list ?: @[]) forKey:@"ttvc_keywords"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    LoadKeywords();
}

static NSUInteger gKeywordHits;

static BOOL IsOursView(id self) {
    @try {
        UIView *lv = (UIView *)self;
        if (!lv) return YES;
        if (gPanelWin && lv.window == gPanelWin) return YES;
        if (gStatView && [lv isDescendantOfView:gStatView]) return YES;
        if (gLookBar && [lv isDescendantOfView:gLookBar]) return YES;
    } @catch (NSException *e) { return YES; }
    return NO;
}

static BOOL PureDigits(NSString *s) {
    if (s.length == 0 || s.length > 12) return NO;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c < '0' || c > '9') return NO;
    }
    return YES;
}

/// TT 主页的每个数字位都有 id 常量（TTSCHomeMyProfileIds 的 idFollowersCount 等），
/// 这些常量会被设成控件 identifier。按 identifier 改数字，比猜文案准得多。
static NSString *LookByIdentifier(UIView *v, NSString *text) {
    if (!gFeat[FeatProfileFake] || !v) return nil;
    NSString *ident = nil;
    @try { ident = v.accessibilityIdentifier; } @catch (NSException *e) { return nil; }
    if (!ident.length) return nil;
    NSString *l = [ident lowercaseString];

    if ([l containsString:@"userid"]) {
        return gFakeID.length ? gFakeID : nil;
    }
    if (!PureDigits(text)) return nil;   // 只在原文本是纯数字时替换，避免吃掉“粉丝”这类后缀

    NSInteger v2 = -1;
    if ([l containsString:@"visitor"]) {
        v2 = gFakeVisitors;
    } else if ([l containsString:@"followerscount"] || [l containsString:@"idfollowers"]) {
        v2 = FakeInt(@"ttvc_fake_fans");
    } else if ([l containsString:@"followingcount"] || [l containsString:@"idfollowing"]) {
        v2 = FakeInt(@"ttvc_fake_follow");
    } else if ([l containsString:@"likecount"] || [l containsString:@"likes"]) {
        v2 = FakeInt(@"ttvc_fake_likes");
    }
    if (v2 < 0) return nil;
    return [NSString stringWithFormat:@"%ld", (long)v2];
}

/// 所有文本控件（UILabel / YYLabel / UITextView）共用的改写入口。
/// 主页用的是 YYLabel（富文本异步渲染），只 hook UILabel 的话主页数字永远改不到，
/// 这就是「主页访客数不显示、点进二级页才显示」的真正原因。
static NSString *TTVRewriteTextFor(id self, NSString *text) {
    if (!gLookTextOn || text.length == 0 || text.length > 40) return text;
    if (IsOursView(self)) return text;
    @try {
        NSString *byId = LookByIdentifier((UIView *)self, text);
        if (byId.length) {
            if (gLookTextHits < 20) {
                gLookTextHits++;
                TLog(ChProfile, @"按控件 ID 改数字 %@ → %@", text, byId);
            }
            return byId;
        }
    } @catch (NSException *e) {}
    @try {
        NSString *t2 = LookRewriteText(text);
        if (t2 && t2 != text) {
            if (gLookTextHits < 20) {
                gLookTextHits++;
                TLog(ChLook, @"文案 %@ → %@", text, t2);
            }
            return t2;
        }
    } @catch (NSException *e) {}
    return text;
}

/// 关键词过滤：命中返回 @""（调用方据此显示空白）
static NSString *TTVKeywordFilter(id self, NSString *text) {
    if (!gFeat[FeatKeyword] || gKeywordsCount == 0 || text.length == 0 || text.length > 300) {
        return text;
    }
    if (IsOursView(self)) return text;
    for (NSString *kw in gKeywords) {
        if (!kw.length) continue;
        BOOL hit = NO;
        @try { hit = [text containsString:kw]; } @catch (NSException *e) { hit = NO; }
        if (!hit) continue;
        gKeywordHits++;
        if (gKeywordHits <= 25) {
            TLog(ChKeyword, @"屏蔽：%@", text.length > 60 ? [text substringToIndex:60] : text);
        }
        return @"";
    }
    return text;
}

static void TTVSetText(id self, SEL _cmd, NSString *text) {
    // 热路径：私聊/公屏每次刷新都会走这里，必须最先做最便宜的判断，
    // 命中才写日志且限量，否则房间会被刷日志拖到卡死。
    text = TTVRewriteTextFor(self, text);
    text = TTVKeywordFilter(self, text);
    if (gOrigLabelSetText) gOrigLabelSetText(self, _cmd, text);
}

static void (*gOrigYYSetText)(id, SEL, NSString *);
static void TTVYYSetText(id self, SEL _cmd, NSString *text) {
    if (gLookTextOn || gFeat[FeatKeyword]) {
        text = TTVRewriteTextFor(self, text);
        text = TTVKeywordFilter(self, text);
    }
    if (gOrigYYSetText) gOrigYYSetText(self, _cmd, text);
}

static void (*gOrigLabelSetAttr)(id, SEL, NSAttributedString *);
static void (*gOrigYYSetAttr)(id, SEL, NSAttributedString *);

static void TTVSetAttrCommon(id self, SEL _cmd, NSAttributedString *as, void (*orig)(id, SEL, NSAttributedString *)) {
    NSAttributedString *out = as;
    if ((gLookTextOn || gFeat[FeatKeyword]) && [as isKindOfClass:[NSAttributedString class]] && as.length) {
        NSString *s = as.string;
        NSString *n = TTVRewriteTextFor(self, s);
        n = TTVKeywordFilter(self, n);
        if (![n isEqualToString:s]) {
            @try {
                NSMutableAttributedString *m = [as mutableCopy];
                [m replaceCharactersInRange:NSMakeRange(0, m.length) withString:n];
                out = m;
            } @catch (NSException *e) { out = as; }
        }
    }
    if (orig) orig(self, _cmd, out);
}

static void TTVSetAttrLabel(id self, SEL _cmd, NSAttributedString *as) {
    TTVSetAttrCommon(self, _cmd, as, gOrigLabelSetAttr);
}
static void TTVSetAttrYY(id self, SEL _cmd, NSAttributedString *as) {
    TTVSetAttrCommon(self, _cmd, as, gOrigYYSetAttr);
}

static void InstallKeywordHooks(void) {
    LoadKeywords();

    Method m = class_getInstanceMethod([UILabel class], @selector(setText:));
    if (m) {
        gOrigLabelSetText = (void *)method_getImplementation(m);
        method_setImplementation(m, (IMP)TTVSetText);
        gHookOK++;
        gFeatHook[FeatKeyword]++;
    } else gHookMiss++;

    // 富文本：主页 / 个人卡的很多数字是 attributedText 拼出来的
    Method ma = class_getInstanceMethod([UILabel class], @selector(setAttributedText:));
    if (ma) {
        gOrigLabelSetAttr = (void *)method_getImplementation(ma);
        method_setImplementation(ma, (IMP)TTVSetAttrLabel);
        gHookOK++;
    } else gHookMiss++;

    // YYLabel：TT 的动态流、主页头部、公屏都用它渲染
    Class yl = objc_getClass("YYLabel");
    if (yl) {
        Method my = class_getInstanceMethod(yl, @selector(setText:));
        if (my) {
            gOrigYYSetText = (void *)method_getImplementation(my);
            method_setImplementation(my, (IMP)TTVYYSetText);
            gHookOK++;
        } else gHookMiss++;

        Method myc = class_getInstanceMethod(yl, @selector(setAttributedText:));
        if (myc) {
            gOrigYYSetAttr = (void *)method_getImplementation(myc);
            method_setImplementation(myc, (IMP)TTVSetAttrYY);
            gHookOK++;
        } else gHookMiss++;
    } else gHookMiss += 2;

    TLog(ChScan, @"已装文本钩子：UILabel / 富文本 / YYLabel（词表 %lu 个）",
         (unsigned long)gKeywords.count);
}

#pragma mark - 装扮 / 特别关心

static void InstallDressHooks(void) {
    // 聊天背景
    Class bg = objc_getClass("TTChatBackgroundInfo");
    if (bg) InstallFakeU32Pos(bg, "dressId", @"ttvc_fake_chatbg", FeatDressFake);
    else gHookMiss++;

    // 房间装扮：dressId + isUse（未使用改成使用中）
    Class rd = objc_getClass("TTRoomBackgroundDressInfo");
    if (rd) {
        InstallFakeU32Pos(rd, "dressId", @"ttvc_fake_dress", FeatDressFake);
        SEL sel = sel_registerName("isUse");
        Method m = NULL;
        if (OwnMethod(rd, sel, &m) && !MethodTaken(m, @"-[TTRoomBackgroundDressInfo isUse] → 装扮")) {
            IMP orig = method_getImplementation(m);
            method_setImplementation(m, imp_implementationWithBlock(^BOOL(id self) {
                if (FeatOn(FeatDressFake) && FakeInt(@"ttvc_fake_dress") > 0) return YES;
                return ((BOOL (*)(id, SEL))orig)(self, sel);
            }));
            gHookOK++;
            gFeatHook[FeatDressFake]++;
        }
    } else gHookMiss++;

    Class sp = objc_getClass("TTSuperPlayer");
    if (sp) {
        InstallFakeU32Pos(sp, "msgBubbleDressId", @"ttvc_fake_bubble", FeatDressFake);
        InstallFakeBoolArg(sp, "isSpecialConcern:", @"ttvc_fake_care", FeatDressFake);
    } else gHookMiss += 2;

    // 会话列表 / 联系人列表上的「特别关心」标记
    InstallFakeBoolNoArg(objc_getClass("ConversationCell"), "isSpecialConcern", @"ttvc_fake_care", FeatDressFake);
    InstallFakeBoolNoArg(objc_getClass("ContactListCell"), "isSpecialConcern", @"ttvc_fake_care", FeatDressFake);
    InstallFakeBoolArg(objc_getClass("IMHomeViewController"), "isSpecialConcernConversation:",
                       @"ttvc_fake_care", FeatDressFake);

    TLog(ChDress, @"装扮 hook：房间=%@ · 关心=%@ · 背景=%@ · 气泡=%@（已装 %lu）",
         FakeInt(@"ttvc_fake_dress") > 0 ? @"开" : @"关",
         FakeInt(@"ttvc_fake_care") > 0 ? @"开" : @"关",
         FakeInt(@"ttvc_fake_chatbg") > 0 ? @"开" : @"关",
         FakeInt(@"ttvc_fake_bubble") > 0 ? @"开" : @"关",
         (unsigned long)gFeatHook[FeatDressFake]);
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
        TLog(ChScan, @"===== 开始安装 hooks (v15) =====");
        @try { InstallMsgHooks(); }      @catch (NSException *e) { TLog(ChScan, @"消息 hook 异常 %@", e.reason); }
        @try { InstallGiftStatHooks(); } @catch (NSException *e) { TLog(ChScan, @"礼物统计 hook 异常 %@", e.reason); }
        @try { InstallGiftHooks(); }     @catch (NSException *e) { TLog(ChScan, @"礼物 hook 异常 %@", e.reason); }
        @try { InstallEnterHooks(); }    @catch (NSException *e) { TLog(ChScan, @"进场 hook 异常 %@", e.reason); }
        @try { InstallFakeHooks(); }     @catch (NSException *e) { TLog(ChScan, @"伪装 hook 异常 %@", e.reason); }
        @try { InstallBadgeHooks(); }    @catch (NSException *e) { TLog(ChScan, @"红点 hook 异常 %@", e.reason); }
        @try { InstallRoomAdHooks(); }   @catch (NSException *e) { TLog(ChScan, @"房间广告 hook 异常 %@", e.reason); }
        @try { InstallLookHooks(); }     @catch (NSException *e) { TLog(ChScan, @"外观 hook 异常 %@", e.reason); }
        @try { InstallDressHooks(); }    @catch (NSException *e) { TLog(ChScan, @"装扮 hook 异常 %@", e.reason); }
        @try { InstallProfileFallback(); } @catch (NSException *e) { TLog(ChScan, @"主页兜底异常 %@", e.reason); }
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
    [s appendString:@"TT 增强 v17 · 多功能版\n"];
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

#pragma mark - 面板（独立窗口，不再用 present，避免盖在房间窗口下面）

static void HidePanel(void);

@interface TTSPanelVC : UIViewController <UIGestureRecognizerDelegate>
@property (nonatomic, copy)   void (^sheetSave)(NSString *text, NSInteger idx);
@property (nonatomic, assign) NSInteger sheetSel;
@end

@implementation TTSPanelVC {
    UISegmentedControl *_seg;
    UIView *_pageFunc;
    UIView *_pageFake;
    UIView *_pageLook;
    UIView *_pageLog;
    UITextView *_tv;
    UILabel *_stat;
    UIScrollView *_chipBar;
    TTLogCh _filter;
    NSMutableArray<UIButton *> *_chips;
    NSMutableArray<UIButton *> *_fakeBtns;
    NSMutableDictionary<NSNumber *, UIButton *> *_lookBtns;
    NSLayoutConstraint *_headerTop;
    BOOL _didLayoutOnce;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // 自定义窗口里 safeAreaInsets 有时是 0，顶栏会贴到屏幕最上沿把「关闭」压到刘海下面。
    // 这里按实测安全区兜底：至少给 56pt 顶距，任何机型都点得到。
    CGFloat safeTop = self.view.safeAreaInsets.top;
    CGFloat want = MAX(safeTop + 8, 56);
    if (fabs(_headerTop.constant - want) > 0.5) {
        _headerTop.constant = want;
    }
    if (!_didLayoutOnce && self.view.bounds.size.height > 100) {
        _didLayoutOnce = YES;
        TLog(ChCore, @"面板布局：%.0fx%.0f · 安全区顶 %.0f · 顶栏 %.0f",
             self.view.bounds.size.width, self.view.bounds.size.height, safeTop, want);
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    _chips = [NSMutableArray array];
    _fakeBtns = [NSMutableArray array];
    _lookBtns = [NSMutableDictionary dictionary];
    _filter = ChCore;

    // 自绘顶栏：不再依赖导航控制器，窗口直接承载
    UIView *header = [UIView new];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:header];

    UILabel *title = RowLabel(@"TT 增强 v17", 17, UIFontWeightSemibold, [UIColor labelColor]);
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:title];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [close setTitleColor:BrandBlue() forState:UIControlStateNormal];
    [close addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:close];

    // 顶部拖拽把手：上部有一块可抓区域，往下拖就能关，不用非要去点「关闭」两个字
    UIView *grab = [UIView new];
    grab.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.32];
    grab.layer.cornerRadius = 2.5;
    grab.layer.cornerCurve = kCACornerCurveContinuous;
    grab.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:grab];
    UIPanGestureRecognizer *drag =
        [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPanelDrag:)];
    [grab addGestureRecognizer:drag];
    grab.userInteractionEnabled = YES;

    UIButton *refresh = [UIButton buttonWithType:UIButtonTypeSystem];
    [refresh setTitle:@"刷新" forState:UIControlStateNormal];
    refresh.titleLabel.font = [UIFont systemFontOfSize:15];
    [refresh setTitleColor:BrandBlue() forState:UIControlStateNormal];
    [refresh addTarget:self action:@selector(onRefresh) forControlEvents:UIControlEventTouchUpInside];
    refresh.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:refresh];

    _seg = [[UISegmentedControl alloc] initWithItems:@[@"功能", @"伪装", @"外观", @"日志"]];
    _seg.selectedSegmentIndex = 0;
    [_seg addTarget:self action:@selector(onSeg:) forControlEvents:UIControlEventValueChanged];
    _seg.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_seg];

    _pageFunc = [self buildFuncPage];
    _pageFake = [self buildFakePage];
    _pageLook = [self buildLookPage];
    _pageLog  = [self buildLogPage];
    [self.view addSubview:_pageFunc];
    [self.view addSubview:_pageFake];
    [self.view addSubview:_pageLook];
    [self.view addSubview:_pageLog];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    _headerTop = [header.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:56];
    NSMutableArray *cs = [NSMutableArray array];
    [cs addObjectsFromArray:@[
        _headerTop,
        [header.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [header.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [header.heightAnchor constraintEqualToConstant:48],

        [grab.bottomAnchor constraintEqualToAnchor:header.topAnchor constant:-6],
        [grab.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [grab.widthAnchor constraintEqualToConstant:44],
        [grab.heightAnchor constraintEqualToConstant:5],

        [title.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:16],
        [title.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],

        [close.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-16],
        [close.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],

        [refresh.trailingAnchor constraintEqualToAnchor:close.leadingAnchor constant:-16],
        [refresh.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],

        [_seg.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:4],
        [_seg.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [_seg.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [_seg.heightAnchor constraintEqualToConstant:32],
    ]];
    for (UIView *p in @[_pageFunc, _pageFake, _pageLook, _pageLog]) {
        [cs addObjectsFromArray:@[
            [p.topAnchor constraintEqualToAnchor:_seg.bottomAnchor constant:8],
            [p.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
            [p.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
            [p.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        ]];
    }
    [NSLayoutConstraint activateConstraints:cs];

    _pageFake.hidden = YES;
    _pageLook.hidden = YES;
    _pageLog.hidden = YES;

    [self refreshFakeRows];
    [self refreshLookRows];
    dispatch_async(dispatch_get_main_queue(), ^{ [self onRefresh]; });
}

- (void)onClose { HidePanel(); }

- (void)onPanelDrag:(UIPanGestureRecognizer *)g {
    CGFloat dy = [g translationInView:self.view].y;
    if (dy < 0) dy = 0;
    if (g.state == UIGestureRecognizerStateChanged) {
        self.view.transform = CGAffineTransformMakeTranslation(0, dy);
        return;
    }
    if (g.state == UIGestureRecognizerStateEnded ||
        g.state == UIGestureRecognizerStateCancelled) {
        if (dy > 110) {
            HidePanel();
        } else {
            [UIView animateWithDuration:0.22 delay:0
                                options:UIViewAnimationOptionCurveEaseOut
                             animations:^{
                self.view.transform = CGAffineTransformIdentity;
            } completion:nil];
        }
    }
}

- (void)onResetFeat {
    ResetFeatConfig();
    FeatLoad();
    LookLoad();
    ApplyTheme();
    ApplyStatVisible();
    ApplyLookVisible();
    [self refreshFakeRows];
    [self refreshLookRows];
    [self closeSheet];
    TLog(ChCore, @"功能配置已恢复默认");
}

- (void)onResetFake {
    ResetFakeConfig();
    [self refreshFakeRows];
    [self refreshLookRows];
    ApplyStatVisible();
    ApplyLookVisible();
    [self closeSheet];
    TLog(ChCore, @"伪装配置已恢复默认");
}

- (void)onCopyRepo {
    UIPasteboard *p = [UIPasteboard generalPasteboard];
    p.string = @"https://github.com/jxn0889/ttvoice-tweak-build";
    TLog(ChCore, @"仓库地址已复制");
}

- (UIView *)swRow:(TTFeat)f {
    // desc 是 C 字符串且含中文，必须用 stringWithUTF8String 转，直接 %s 会乱码
    NSString *desc = [NSString stringWithUTF8String:kFeat[f].desc] ?: @"";
    NSString *sub = desc;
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
    UIView *roomCard = Card(@"房间", @[
        [self swRow:FeatGift],
        [self swRow:FeatEnterHide],
        [self swRow:FeatGiftStat],
        [self swRow:FeatWelcome],
        ButtonRow(@"设置欢迎语模板…", self, @selector(onEditWelcome)),
        [self swRow:FeatKeyword],
        ButtonRow(@"设置屏蔽关键词…", self, @selector(onEditKeywords)),
        [self swRow:FeatBarrage],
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
        ButtonRow(@"配置恢复（只重置功能开关）", self, @selector(onResetFeat)),
        ButtonRow(@"重新安装全部 hook", self, @selector(onRescan)),
        ButtonRow(@"探测类名（定位界面用）", self, @selector(onProbe)),
        ButtonRow(@"全部关闭（急停）", self, @selector(onAllOff)),
        ButtonRow(@"清空崩溃日志", self, @selector(onClearCrash)),
        ButtonRow(@"复制完整日志", self, @selector(onCopy)),
    ]);

    _stat = RowLabel(@"", 11.5, UIFontWeightRegular, [UIColor secondaryLabelColor]);
    _stat.numberOfLines = 0;
    UIView *statCard = Card(@"状态", @[_stat]);

    UILabel *about1 = RowLabel(@"本插件由 bro浩 开发", 13.5, UIFontWeightSemibold,
                               [UIColor labelColor]);
    UILabel *about2 = RowLabel(@"源码已开源到 GitHub：github.com/jxn0889/ttvoice-tweak-build",
                               11.5, UIFontWeightRegular, [UIColor secondaryLabelColor]);
    about2.numberOfLines = 0;
    UILabel *about3 = RowLabel(@"仅供学习研究，请勿用于商业或违规用途。", 11,
                               UIFontWeightRegular, [UIColor tertiaryLabelColor]);
    about3.numberOfLines = 0;
    UIView *aboutCard = Card(@"关于", @[
        about1, about2, about3,
        ButtonRow(@"复制仓库地址", self, @selector(onCopyRepo)),
    ]);

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:
        @[adCard, msgCard, roomCard, globalCard, opsCard, statCard, aboutCard]];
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

#pragma mark 伪装页

- (NSString *)fakeDisplay:(int)i {
    NSString *k = FakeKey(i);
    if (kFake[i].isText) {
        NSString *s = FakeStr(k);
        if (!s.length) return @"不改";
        return s.length > 8 ? [[s substringToIndex:8] stringByAppendingString:@"…"] : s;
    }
    NSInteger v = FakeInt(k);
    if (v < 0) return @"不改";
    return [NSString stringWithFormat:@"%ld", (long)v];
}

- (UIView *)fakeRow:(int)i {
    UIView *row = [UIView new];
    NSString *t = [NSString stringWithUTF8String:kFake[i].title] ?: @"?";
    NSString *h = [NSString stringWithUTF8String:kFake[i].hint] ?: @"";

    UILabel *l = RowLabel(t, 15, UIFontWeightRegular, [UIColor labelColor]);
    l.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:l];

    UILabel *s = RowLabel(h, 11, UIFontWeightRegular, [UIColor secondaryLabelColor]);
    s.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:s];

    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.tag = i;
    b.titleLabel.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightMedium];
    [b setTitleColor:BrandBlue() forState:UIControlStateNormal];
    [b setTitle:[self fakeDisplay:i] forState:UIControlStateNormal];
    [b addTarget:self action:@selector(onFakeTap:) forControlEvents:UIControlEventTouchUpInside];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:b];
    [_fakeBtns addObject:b];

    [NSLayoutConstraint activateConstraints:@[
        [l.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [l.topAnchor constraintEqualToAnchor:row.topAnchor constant:8],
        [s.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [s.topAnchor constraintEqualToAnchor:l.bottomAnchor constant:1],
        [b.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [b.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [b.widthAnchor constraintGreaterThanOrEqualToConstant:64],
        [row.heightAnchor constraintEqualToConstant:52],
    ]];
    return row;
}

- (UIView *)buildFakePage {
    UIScrollView *sv = [UIScrollView new];
    sv.alwaysBounceVertical = YES;
    sv.translatesAutoresizingMaskIntoConstraints = NO;

    UIView *master = Card(@"总开关", @[
        [self swRow:FeatPostFake],
        [self swRow:FeatProfileFake],
    ]);

    UIView *postCard = Card(@"帖子数字（动态 / 圈子 / 图文卡）", @[
        [self fakeRow:0], [self fakeRow:1], [self fakeRow:2], [self fakeRow:3],
    ]);
    UIView *profCard = Card(@"我的主页 / 个人卡", @[
        [self fakeRow:4], [self fakeRow:5], [self fakeRow:6], [self fakeRow:7],
        [self fakeRow:8], [self fakeRow:9], [self fakeRow:10], [self fakeRow:11],
        [self fakeRow:12], [self fakeRow:13], [self fakeRow:14],
    ]);
    UIView *textCard = Card(@"文本与 ID", @[
        [self fakeRow:15], [self fakeRow:16], [self fakeRow:17],
    ]);
    UIView *dressCard = Card(@"装扮与特别关心", @[
        [self swRow:FeatDressFake],
        [self fakeRow:18], [self fakeRow:19], [self fakeRow:20], [self fakeRow:21],
    ]);

    UILabel *note = RowLabel(@"点右边的数字直接改；填 -1 表示这一项不伪装。等级三项默认 100（最高）。"
                             @"装扮 / 背景 / 气泡填 1 以上生效，0 或 -1 表示不改。"
                             @"所有数据只改本机显示，服务器和别人看到的仍是真实值。",
                             11.5, UIFontWeightRegular, [UIColor secondaryLabelColor]);
    note.numberOfLines = 0;
    UIView *noteCard = Card(@"说明", @[note]);

    UIView *resetCard = Card(@"维护", @[
        ButtonRow(@"配置恢复（只重置伪装数据）", self, @selector(onResetFake)),
    ]);

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:
        @[master, postCard, profCard, textCard, dressCard, resetCard, noteCard]];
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

- (void)refreshFakeRows {
    for (UIButton *b in _fakeBtns) {
        NSInteger i = b.tag;
        if (i < 0 || i >= kFakeCount) continue;
        [b setTitle:[self fakeDisplay:(int)i] forState:UIControlStateNormal];
    }
}

- (void)closeSheet {
    [[self.view viewWithTag:9001] removeFromSuperview];
    [[self.view viewWithTag:9003] removeFromSuperview];
    [self.view endEditing:YES];
    self.sheetSave = nil;
}

- (void)onSheetCancel:(id)sender { [self closeSheet]; }

- (void)onSheetButton:(UIButton *)b {
    if (b.tag == 9101) { [self closeSheet]; return; }
    void (^save)(NSString *, NSInteger) = self.sheetSave;
    if (b.tag == 9102) {
        UITextField *tf = (UITextField *)[self.view viewWithTag:9002];
        NSString *t = tf.text ?: @"";
        NSInteger sel = self.sheetSel;
        [self closeSheet];
        if (save) save(t, sel);
        return;
    }
    NSString *title = [b titleForState:UIControlStateNormal] ?: @"";
    NSInteger idx = b.tag;
    [self closeSheet];
    if (save) save(title, idx);
}

// 面板内自绘弹层：不再用 UIAlertController。
// 之前用系统 alert，面板本身在独立窗口里，alert 的转场和窗口切换互相等，
// 表现就是「上一个弹窗没关掉，新的弹不出来」。
- (void)sheetWithTitle:(NSString *)title
                   sub:(NSString *)sub
                  text:(NSString *)text
               numeric:(BOOL)numeric
               choices:(NSArray<NSString *> *)choices
              selected:(NSInteger)sel
                onSave:(void (^)(NSString *, NSInteger))save {
    [self closeSheet];

    UIView *dim = [[UIView alloc] initWithFrame:self.view.bounds];
    dim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.38];
    dim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    dim.tag = 9001;
    [self.view addSubview:dim];
    [dim addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self
                                                                    action:@selector(onSheetCancel:)]];

    UIView *card = [[UIView alloc] initWithFrame:CGRectZero];
    card.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    card.layer.cornerRadius = 16;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.tag = 9003;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:card];

    UIStackView *col = [UIStackView new];
    col.axis = UILayoutConstraintAxisVertical;
    col.spacing = 10;
    col.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:col];

    [col addArrangedSubview:RowLabel(title, 16, UIFontWeightSemibold, [UIColor labelColor])];

    if (choices.count) {
        UIScrollView *list = [UIScrollView new];
        list.showsVerticalScrollIndicator = YES;
        list.translatesAutoresizingMaskIntoConstraints = NO;
        UIStackView *inner = [UIStackView new];
        inner.axis = UILayoutConstraintAxisVertical;
        inner.spacing = 2;
        inner.translatesAutoresizingMaskIntoConstraints = NO;
        [list addSubview:inner];
        NSInteger idx = 0;
        for (NSString *opt in choices) {
            UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
            [b setTitle:opt forState:UIControlStateNormal];
            b.titleLabel.font = [UIFont systemFontOfSize:15
                                                    weight:(idx == sel ? UIFontWeightSemibold
                                                                       : UIFontWeightRegular)];
            [b setTitleColor:(idx == sel ? BrandBlue() : [UIColor labelColor])
                    forState:UIControlStateNormal];
            b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
            b.tag = idx;
            [b.heightAnchor constraintEqualToConstant:38].active = YES;
            [b addTarget:self action:@selector(onSheetButton:)
                forControlEvents:UIControlEventTouchUpInside];
            [inner addArrangedSubview:b];
            idx++;
        }
        [NSLayoutConstraint activateConstraints:@[
            [inner.topAnchor constraintEqualToAnchor:list.topAnchor],
            [inner.leadingAnchor constraintEqualToAnchor:list.leadingAnchor constant:2],
            [inner.trailingAnchor constraintEqualToAnchor:list.trailingAnchor constant:-2],
            [inner.bottomAnchor constraintEqualToAnchor:list.bottomAnchor],
            [inner.widthAnchor constraintEqualToAnchor:list.widthAnchor constant:-4],
        ]];
        [list.heightAnchor constraintEqualToConstant:MIN(300.0, choices.count * 40.0 + 4)].active = YES;
        [col addArrangedSubview:list];
    } else {
        UITextField *tf = [UITextField new];
        tf.text = text;
        tf.tag = 9002;
        tf.font = [UIFont monospacedSystemFontOfSize:15 weight:UIFontWeightRegular];
        tf.backgroundColor = [UIColor tertiarySystemGroupedBackgroundColor];
        tf.layer.cornerRadius = 10;
        tf.layer.cornerCurve = kCACornerCurveContinuous;
        tf.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 1)];
        tf.leftViewMode = UITextFieldViewModeAlways;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
        if (numeric) tf.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
        tf.translatesAutoresizingMaskIntoConstraints = NO;
        [tf.heightAnchor constraintEqualToConstant:42].active = YES;
        [col addArrangedSubview:tf];

        if (sub.length) {
            UILabel *sl = RowLabel(sub, 11.5, UIFontWeightRegular, [UIColor secondaryLabelColor]);
            sl.numberOfLines = 0;
            [col addArrangedSubview:sl];
        }
    }

    UIStackView *btns = [UIStackView new];
    btns.axis = UILayoutConstraintAxisHorizontal;
    btns.distribution = UIStackViewDistributionFillEqually;
    btns.spacing = 10;
    for (NSInteger k = 0; k < 2; k++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.tag = (k == 0 ? 9101 : 9102);
        [b setTitle:(k == 0 ? @"取消" : @"保存") forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        [b setTitleColor:(k == 0 ? [UIColor secondaryLabelColor] : BrandBlue())
                forState:UIControlStateNormal];
        b.backgroundColor = [UIColor tertiarySystemGroupedBackgroundColor];
        b.layer.cornerRadius = 10;
        b.layer.cornerCurve = kCACornerCurveContinuous;
        [b addTarget:self action:@selector(onSheetButton:)
            forControlEvents:UIControlEventTouchUpInside];
        [btns addArrangedSubview:b];
    }
    [btns.heightAnchor constraintEqualToConstant:40].active = YES;
    [col addArrangedSubview:btns];

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor constant:(choices.count ? 0 : -70)],
        [card.widthAnchor constraintEqualToConstant:300],
        [col.topAnchor constraintEqualToAnchor:card.topAnchor constant:16],
        [col.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [col.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
        [col.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14],
    ]];

    self.sheetSave = save;
    self.sheetSel = sel;

    if (!choices.count) {
        UITextField *tf = (UITextField *)[self.view viewWithTag:9002];
        dispatch_async(dispatch_get_main_queue(), ^{ [tf becomeFirstResponder]; });
    }
}

- (void)onFakeTap:(UIButton *)b {
    int i = (int)b.tag;
    if (i < 0 || i >= kFakeCount) return;
    NSString *key = FakeKey(i);
    NSString *title = [NSString stringWithUTF8String:kFake[i].title] ?: @"?";
    BOOL isText = kFake[i].isText;
    NSString *cur = isText ? (FakeStr(key) ?: @"")
                           : [NSString stringWithFormat:@"%ld", (long)FakeInt(key)];
    __weak typeof(self) ws = self;
    [self sheetWithTitle:title
                     sub:(isText ? @"留空 = 不伪装" : @"填 -1 = 这一项不伪装；0 就是显示 0")
                    text:cur
                 numeric:!isText
                 choices:nil
                selected:0
                  onSave:^(NSString *t, NSInteger idx) {
        NSString *v = [t stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (isText) FakeSetStr(key, v);
        else FakeSetInt(key, v.length ? (NSInteger)[v integerValue] : -1);
        TLog(kFake[i].feat == FeatPostFake ? ChPost : ChProfile,
             @"%@ → %@", title, v.length ? v : @"不改");
        [ws refreshFakeRows];
        if (gLookChip || gLookCard) ApplyLookVisible();
    }];
}

#pragma mark 外观页

- (UIView *)pickRow:(NSInteger)tag title:(NSString *)t sub:(NSString *)sub {
    UIView *row = [UIView new];
    UILabel *l = RowLabel(t, 15, UIFontWeightRegular, [UIColor labelColor]);
    l.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:l];

    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.tag = tag;
    b.titleLabel.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightMedium];
    [b setTitleColor:BrandBlue() forState:UIControlStateNormal];
    [b setTitle:@"—" forState:UIControlStateNormal];
    [b addTarget:self action:@selector(onLookPick:) forControlEvents:UIControlEventTouchUpInside];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:b];
    if (!_lookBtns) _lookBtns = [NSMutableDictionary dictionary];
    _lookBtns[@(tag)] = b;

    NSMutableArray *cs = [NSMutableArray arrayWithArray:@[
        [l.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [l.topAnchor constraintEqualToAnchor:row.topAnchor constant:9],
        [b.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [b.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [b.leadingAnchor constraintGreaterThanOrEqualToAnchor:l.trailingAnchor constant:8],
    ]];
    if (sub.length) {
        UILabel *sl = RowLabel(sub, 11, UIFontWeightRegular, [UIColor secondaryLabelColor]);
        sl.translatesAutoresizingMaskIntoConstraints = NO;
        [row addSubview:sl];
        [cs addObjectsFromArray:@[
            [sl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
            [sl.topAnchor constraintEqualToAnchor:l.bottomAnchor constant:1],
            [sl.trailingAnchor constraintLessThanOrEqualToAnchor:b.leadingAnchor constant:-8],
            [row.heightAnchor constraintEqualToConstant:56],
        ]];
    } else {
        [cs addObject:[row.heightAnchor constraintEqualToConstant:44]];
    }
    [NSLayoutConstraint activateConstraints:cs];
    return row;
}

- (void)setPick:(NSInteger)tag value:(NSString *)v {
    UIButton *b = _lookBtns[@(tag)];
    if (!b) return;
    [b setTitle:(v.length ? v : @"—") forState:UIControlStateNormal];
}

- (void)refreshLookRows {
    LookLoad();
    NSArray *mem = @[@"关闭", @"超级玩家", @"SVIP", @"年费 SVIP"];
    NSInteger mi = gLookMember;
    if (mi < 0 || mi > 3) mi = 0;
    [self setPick:2000 value:mem[(NSUInteger)mi]];
    [self setPick:2001 value:(gLookNoble > 0 ? LookNobleTitle(gLookNoble) : @"关闭")];
    [self setPick:2002 value:[NSString stringWithFormat:@"%ld", (long)gLookNobleValue]];
    [self setPick:2003 value:[NSString stringWithFormat:@"%ld 天", (long)gLookNobleDays]];
    [self setPick:2004 value:gLookNobleBottom];
    [self setPick:2005 value:(gLookMystery ? @"已开启" : @"关闭")];
    [self setPick:2006 value:[NSString stringWithFormat:@"%ld", (long)gLookMysteryLevel]];
}

- (void)onLookSwitch:(UISwitch *)sw {
    LookSetInt(sw.tag == 3000 ? @"ttvc_look_chip" : @"ttvc_look_card", sw.on ? 1 : 0);
    LookLoad();
    ApplyLookVisible();
    TLog(ChLook, @"%@ %@", (sw.tag == 3000 ? @"会员徽章浮层" : @"贵族卡浮层"),
         sw.on ? @"开" : @"关");
}

- (void)onLookPick:(UIButton *)b {
    NSInteger tag = b.tag;
    __weak typeof(self) ws = self;

    if (tag == 2000) {
        [self sheetWithTitle:@"会员类型" sub:nil text:nil numeric:NO
                     choices:@[@"关闭", @"超级玩家", @"SVIP", @"年费 SVIP"]
                    selected:gLookMember
                      onSave:^(NSString *t, NSInteger idx) {
            LookSetInt(@"ttvc_look_member", idx);
            LookLoad();
            ApplyLookVisible();
            TLog(ChLook, @"会员类型 → %@", t);
            [ws refreshLookRows];
        }];
        return;
    }
    if (tag == 2001) {
        NSMutableArray *opts = [NSMutableArray arrayWithObject:@"关闭"];
        for (int i = 1; i < kLookNobleTitleCount; i++) [opts addObject:kLookNobleTitles[i]];
        [self sheetWithTitle:@"贵族称号" sub:nil text:nil numeric:NO
                     choices:opts selected:gLookNoble
                      onSave:^(NSString *t, NSInteger idx) {
            LookSetInt(@"ttvc_look_noble", idx);
            LookLoad();
            ApplyLookVisible();
            TLog(ChLook, @"贵族称号 → %@", t);
            [ws refreshLookRows];
        }];
        return;
    }
    if (tag == 2002 || tag == 2003) {
        BOOL isVal = (tag == 2002);
        [self sheetWithTitle:(isVal ? @"当前贵族值" : @"剩余天数")
                         sub:@"只改本机显示"
                        text:[NSString stringWithFormat:@"%ld", (long)(isVal ? gLookNobleValue : gLookNobleDays)]
                     numeric:YES choices:nil selected:0
                      onSave:^(NSString *t, NSInteger idx) {
            NSInteger v = (NSInteger)[t integerValue];
            LookSetInt(isVal ? @"ttvc_look_noble_value" : @"ttvc_look_noble_days", v);
            LookLoad();
            ApplyLookVisible();
            TLog(ChLook, @"%@ → %ld", (isVal ? @"贵族值" : @"剩余天数"), (long)v);
            [ws refreshLookRows];
        }];
        return;
    }
    if (tag == 2004) {
        [self sheetWithTitle:@"贵族卡底部文案"
                         sub:@"界面里「暂未成为贵族」会替换成这句"
                        text:gLookNobleBottom
                     numeric:NO choices:nil selected:0
                      onSave:^(NSString *t, NSInteger idx) {
            NSString *v = [t stringByTrimmingCharactersInSet:
                           [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            LookSetStr(@"ttvc_look_noble_bottom", v.length ? v : @"已成为贵族");
            LookLoad();
            ApplyLookVisible();
            [ws refreshLookRows];
        }];
        return;
    }
    if (tag == 2005) {
        [self sheetWithTitle:@"神秘人身份" sub:@"开通状态本地显示" text:nil numeric:NO
                     choices:@[@"关闭", @"已开启"] selected:(gLookMystery ? 1 : 0)
                      onSave:^(NSString *t, NSInteger idx) {
            LookSetInt(@"ttvc_look_mystery", idx == 1 ? 1 : 0);
            LookLoad();
            ApplyLookVisible();
            TLog(ChLook, @"神秘人 → %@", t);
            [ws refreshLookRows];
        }];
        return;
    }
    if (tag == 2006) {
        [self sheetWithTitle:@"神秘人等级" sub:@"身份卡上的等级数字"
                        text:[NSString stringWithFormat:@"%ld", (long)gLookMysteryLevel]
                     numeric:YES choices:nil selected:0
                      onSave:^(NSString *t, NSInteger idx) {
            NSInteger v = (NSInteger)[t integerValue];
            if (v <= 0) v = 1;
            LookSetInt(@"ttvc_look_mystery_level", v);
            LookLoad();
            [ws refreshLookRows];
        }];
        return;
    }
}

- (UIView *)buildLookPage {
    UIScrollView *sv = [UIScrollView new];
    sv.alwaysBounceVertical = YES;
    sv.translatesAutoresizingMaskIntoConstraints = NO;

    UIView *memCard = Card(@"会员标识（主页生效）", @[
        [self pickRow:2000 title:@"会员类型" sub:@"关闭 / 超级玩家 / SVIP / 年费 SVIP"],
        SwitchRow(@"徽章浮层（兜底）", @"主页没渲染会员图标时，用 TT 原图在左上角补一个",
                  gLookChip, 3000, self, @selector(onLookSwitch:)),
    ]);

    UIView *nobleCard = Card(@"贵族特权（主页生效）", @[
        [self pickRow:2001 title:@"贵族称号" sub:@"少爵 / 男爵 … 国王，主页贵族入口显示已开通"],
        [self pickRow:2002 title:@"当前贵族值" sub:@"贵族界面底部数字"],
        [self pickRow:2003 title:@"剩余天数" sub:@"贵族界面剩余时间"],
        [self pickRow:2004 title:@"底部文案" sub:@"「暂未成为贵族」会替换成这句"],
        SwitchRow(@"贵族卡浮层（兜底）", @"主页没渲染贵族卡时，左上角补一张",
                  gLookCard, 3001, self, @selector(onLookSwitch:)),
    ]);

    UIView *mysCard = Card(@"神秘人特权（本地）", @[
        [self pickRow:2005 title:@"神秘人身份" sub:@"开通状态本地显示"],
        [self pickRow:2006 title:@"神秘人等级" sub:@"身份卡上的等级数字"],
    ]);

    UILabel *note = RowLabel(@"图标全部用 TT 安装包自带的那套（超级玩家 lv8 / SVIP lv8 / noble_1~9 / "
                             @"神秘人勋章），并把 TT 的“未开通”图标换成“已开通”，所以主页、个人卡、"
                             @"房间公屏上显示的是原生图标，不是自己画的。别人看不到，权益也不会真的生效。",
                             11.5, UIFontWeightRegular, [UIColor secondaryLabelColor]);
    note.numberOfLines = 0;
    UIView *noteCard = Card(@"说明", @[note]);

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:
        @[memCard, nobleCard, mysCard, noteCard]];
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

#pragma mark 日志页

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

- (void)showLog:(TTLogCh)ch {
    _filter = ch;
    _seg.selectedSegmentIndex = 3;
    _pageFunc.hidden = YES;
    _pageFake.hidden = YES;
    _pageLook.hidden = YES;
    _pageLog.hidden = NO;
    [self updateChips];
    [self refreshLogText];
}

- (void)onSeg:(UISegmentedControl *)s {
    NSInteger i = s.selectedSegmentIndex;
    _pageFunc.hidden = (i != 0);
    _pageFake.hidden = (i != 1);
    _pageLook.hidden = (i != 2);
    _pageLog.hidden  = (i != 3);
    if (i == 1) [self refreshFakeRows];
    if (i == 2) [self refreshLookRows];
    if (i == 3) [self refreshLogText];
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
    [self refreshFakeRows];
}

- (void)onFeat:(UISwitch *)s {
    TTFeat f = (TTFeat)s.tag;
    if (f < 0 || f >= FeatCount) return;
    BOOL on = s.isOn;

    if (f == FeatDark && on && FeatOn(FeatLight)) FeatSet(FeatLight, NO);
    if (f == FeatLight && on && FeatOn(FeatDark)) FeatSet(FeatDark, NO);

    FeatSet(f, on);
    TLog(kFeat[f].ch, @"%@ 切到 %@", FName(f), on ? @"开" : @"关");

    if (f == FeatDark || f == FeatLight) ApplyTheme();
    if (f == FeatGiftStat) ApplyStatVisible();
    [self onRefresh];
}

- (void)onAllOff {
    for (int i = 0; i < FeatCount; i++) FeatSet((TTFeat)i, NO);
    ApplyTheme();
    ApplyStatVisible();
    TLog(ChCore, @"已全部关闭（急停）");
    HidePanel();
}

- (void)onEditWelcome {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    NSString *cur = [u stringForKey:@"ttvc_welcome_text"];
    if (![cur isKindOfClass:[NSString class]]) cur = @"";
    UIAlertController *ac = [UIAlertController
        alertControllerWithTitle:@"欢迎语模板"
                         message:@"{name} 会替换成进房用户昵称，最多 60 字"
                  preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = cur;
        tf.placeholder = @"欢迎 {name} 进入直播间～";
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) ws = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *a) {
        NSString *t = ac.textFields.firstObject.text ?: @"";
        [u setObject:t forKey:@"ttvc_welcome_text"];
        [u synchronize];
        TLog(ChWelcome, @"模板 → %@", t);
        [ws onRefresh];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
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
                         message:@"输入关键词，例如 Profile / Personal / Praise / Mic。结果写进「日志 → 安装」"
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
                [ws showLog:ChScan];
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

@end

#pragma mark - 面板窗口

static BOOL gPanelOpening;
static BOOL gPanelClosing;

static void HidePanel(void) {
    if (!gPanelWin || gPanelClosing) return;
    UIWindow *w = gPanelWin;
    UIViewController *vc = w.rootViewController;
    gPanelClosing = YES;
    CGFloat h = w.bounds.size.height > 0 ? w.bounds.size.height
                                         : [UIScreen mainScreen].bounds.size.height;
    // 向下滑出：跟打开时对称，关闭也是「慢慢」的，不是一瞬间消失。
    // 注意不要先归零 transform：用户往下拖到一半松手时，会从当前位置继续滑，不会跳回顶部。
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut
                     animations:^{
        vc.view.transform = CGAffineTransformMakeTranslation(0, h);
    } completion:^(BOOL finished) {
        w.hidden = YES;
        w.rootViewController = nil;
        gPanelWin = nil;
        gPanelClosing = NO;
        @try { [KeyWin() makeKeyWindow]; } @catch (NSException *e) {}
        TLog(ChCore, @"面板已关闭（下滑收尾）");
    }];
}

static void ShowPanel(void) {
    if (gPanelWin || gPanelOpening) return;
    gPanelOpening = YES;
    @try {
        UIWindow *key = KeyWin();
        UIWindow *w = nil;
        if (key.windowScene) w = [[UIWindow alloc] initWithWindowScene:key.windowScene];
        else                 w = [[UIWindow alloc] init];
        if (!w) { TLog(ChCore, @"面板打开失败：建窗口失败"); gPanelOpening = NO; return; }

        w.frame = [UIScreen mainScreen].bounds;
        // 关键修复：窗口层级压过房间自己的窗口，否则面板会被盖住且点不到
        w.windowLevel = UIWindowLevelAlert + 50;
        // 面板自己是不透明的，窗口不需要再加一层黑纱，否则滑入时黑纱先铺满会显得突兀
        w.backgroundColor = [UIColor clearColor];
        TTSPanelVC *vc = [TTSPanelVC new];
        w.rootViewController = vc;
        gPanelWin = w;
        // 打开动画：整块面板从屏幕底部滑到顶部，0.36 秒，带一点回弹
        vc.view.transform = CGAffineTransformMakeTranslation(0, w.bounds.size.height);
        w.hidden = NO;
        [w makeKeyAndVisible];
        [UIView animateWithDuration:0.36 delay:0 usingSpringWithDamping:0.92
              initialSpringVelocity:0.2 options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            vc.view.transform = CGAffineTransformIdentity;
        } completion:nil];
        gPanelClosing = NO;
        TLog(ChCore, @"面板已打开（独立窗口 · level=%.0f）", w.windowLevel);
    } @catch (NSException *e) {
        TLog(ChCore, @"面板打开异常 %@", e.reason);
        gPanelWin = nil;
    }
    gPanelOpening = NO;
}

#pragma mark - 面板手势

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
    // 只挂一个窗口（key window），并且跳过自己的两个浮层窗口。
    // 之前给所有窗口都挂，房间里会出现多个识别器同时触发 → 重复打开面板 → 卡死。
    UIWindow *w = KeyWin();
    if (!w) return;
    if (gPanelWin && w == gPanelWin) return;

    for (UIGestureRecognizer *g in w.gestureRecognizers) {
        if ([g isKindOfClass:[UILongPressGestureRecognizer class]] &&
            ((UILongPressGestureRecognizer *)g).numberOfTouchesRequired == 1) return;
    }

    UILongPressGestureRecognizer *lp =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLongPress:)];
    lp.minimumPressDuration = 0.8;
    lp.numberOfTouchesRequired = 1;
    lp.cancelsTouchesInView = NO;
    lp.delaysTouchesBegan = NO;
    lp.delegate = self;
    [w addGestureRecognizer:lp];
    TLog(ChCore, @"面板手势已挂在窗口 %@", NSStringFromClass([w class]));
    ApplyTheme();
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
        shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    if (gPanelWin) return;          // 已开就忽略，避免重复
    dispatch_async(dispatch_get_main_queue(), ^{
        // 延后一拍：房间手势正在处理时不抢主线程
        ShowPanel();
    });
}

@end

#pragma mark - 入口

static const NSInteger kBuildNo = 17;

__attribute__((constructor)) static void TTVInit(void) {
    @autoreleasepool {
        gT0 = CFAbsoluteTimeGetCurrent();
        InstallCrashCatcher();
        FeatLoad();
        FakeInitDefaults();
        LookLoad();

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
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                @try { ApplyStatVisible(); } @catch (NSException *e) {}
                @try { ApplyLookVisible(); } @catch (NSException *e) {}
            });
        }];

        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            @try { [[TTSPanelHook shared] attach]; } @catch (NSException *e) {}
            @try { ApplyLookVisible(); } @catch (NSException *e) {}
        }];
    }
}
