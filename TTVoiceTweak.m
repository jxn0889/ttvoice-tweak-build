//
//  TTVoiceTweak.m — TT语音 6.90.0 增强模块 v24
//
//  v24 相对 v23 的变化（重要）：
//    1. 修「一进登录页就整屏卡死、点哪都没反应、长按也不出面板」。
//       根因：观众缓存的 setter hook 用 class_getInstanceMethod 取方法，对**继承来的**
//       setter 拿到的是父类同一个 Method；改掉 IMP 之后子类再挂一遍时，存下来的 orig
//       就是自己刚写进去的 block → block 调 block → 无限递归 → 主线程彻底卡住。
//       修法：只挂「自己类里声明」的方法，并用 IMP 去重；同时给缓存提交加去重与上限。
//    2. 进房彻底删掉浮层。不再往窗口上画任何东西 —— 删掉了 TTRoomFeed（全屏公屏/成员条）
//       与 TTRoomHud（房间小胶囊）。改成走 TT 自己的接口：公屏走
//       RealTimeVoiceMessageControl -addMsgToDealMessages:，麦位走 RealTimeMicControl
//       -membersOnMic。数据是本机缓存里的真人，渲染/布局/动画全是官方的。
//
//  v18 相对 v17 的变化：
//    1. 新增「钱包」页：伪T豆 / 红钻余额（本地）、本地送礼 + 本地礼物特效、
//       用伪T豆购买贵族爵位与神秘人（全部只在本机显示，不碰服务器）。
//    2. 新增本地进房：观众来自浏览过的真实主页缓存（自动采集，自己不算），
//       人数自己填，按缓存随机依次进场，公屏飘屏 + 房间 HUD 名单。
//    3. 新增房间 HUD：余额 / 在线人数 / 抱上麦 / 给管理员 / 闭麦 / 开麦，全是本地状态。
//    4. 修广告：不再只是「不显示」，而是把 TT 自己的开屏加载入口与 CSJ 的 5 秒超时一起掐掉。
//    5. 修长按：改用 -[UIWindow sendEvent:] 判定，不再挂手势识别器（一闪就没 + 卡死的根因）；
//       面板窗口改为建一次复用，不再反复 alloc/释放 UIWindow。
//    6. 修会员/贵族图标：补 imageNamed:inBundle:compatibleWithTraitCollection: 这条 Swift 路径，
//       并把「自绘徽章 / 自绘贵族卡」浮层在升级时强制关掉，让原生图标露出来。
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
    ChGlass,      // v28：Tab栏液态玻璃（独立通道，出问题看这里）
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
        case ChGlass:  return @"Tab玻璃";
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
        case ChGlass:  return 120;   // 诊断日志要够长，方便一次看全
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

// v29：清空单个通道的缓冲（诊断前调用，保证诊断行排在最前、不被刷屏淹没）
static void ChClear(TTLogCh ch) {
    TLogLockInit();
    @synchronized (gLock) {
        if (gLogs[ch]) [gLogs[ch] removeAllObjects];
    }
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
    FeatAutoReport,
    FeatSelfOnly,      // v23：伪装只对自己生效（默认开）
    FeatTabGlass,      // v27：底部 Tab 栏液态玻璃背景（图标/切换不变）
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
    [FeatAutoReport]  = {"ttvc_f_auto_report", "脏话自动处理", "检测到脏话当场本地屏蔽并记录",   NO,  NO,  ChKeyword},
    [FeatSelfOnly]    = {"ttvc_f_self_only", "仅自己可见", "伪装只在你的页面生效，别人的主页保持真实", YES, NO,  ChProfile},
    [FeatTabGlass]    = {"ttvc_f_tab_glass", "Tab栏液态玻璃", "底部Tab栏背景加系统玻璃(26+原生/以下磨砂)，图标与切换不变", YES, NO,  ChGlass},
};

static BOOL gFeat[FeatCount];
static uint64_t tt_myUid(void);      // 真实定义在后面的观众缓存模块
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

static void TTVApplyTabGlassNow(void);   // v27：Tab 栏玻璃开关即时生效（定义在 TabGlass 段）

static void FeatSet(TTFeat f, BOOL on) {
    gFeat[f] = on;
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u setObject:@(on) forKey:FKey(f)];
    [u synchronize];
    LookLoad();
    // v27：Tab 栏玻璃开关切换后立即应用/撤销，不必等下次布局
    if (f == FeatTabGlass) {
        dispatch_async(dispatch_get_main_queue(), ^{
            @try { TTVApplyTabGlassNow(); } @catch (NSException *e) {}
        });
    }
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
    {"ttvc_fake_dress",   "房间装扮",      0, NO,  FeatDressFake,   "开关：本机显示为装扮中"},
    {"ttvc_fake_care",    "特别关心",      0, NO,  FeatDressFake,   "开关：会话与名片显示特别关心"},
    {"ttvc_fake_chatbg",  "聊天背景",      0, NO,  FeatDressFake,   "开关：本机聊天背景换装扮"},
    {"ttvc_fake_bubble",  "聊天气泡",      0, NO,  FeatDressFake,   "开关：本机聊天气泡换装扮"},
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

// v20：下面这些的真实定义在文件后面，先在这里声明，避免「先用后定义」。
static NSInteger gLookMember;
static NSInteger LookMemberLv(void);
static NSString *FmtNum(NSInteger v);
static NSInteger WalletCoins(void);
static NSInteger WalletDiamond(void);
static NSString *gFakeID;            // v26：真实定义在外观模块（TT号伪装在此处先用）
static BOOL gLookSelfCtx;            // v26：仅自己可见上下文（真实定义在外观模块）
static const NSInteger kBuildNo;      // v29：真实定义在 7000 行附近（面板/日志在此处先用）
static NSInteger gTTVBackdrop;        // v32：玻璃下方是否真的有内容可折射（1=有）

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

// v23：「仅自己可见」在模型层的判据。
// 读到 uid 且不是我就放行原值（别人的主页保持真实）；
// 读不到 uid 时按「是我」处理，避免把本来能生效的自我伪装也挡掉。
static BOOL TTModelIsSelf(id obj) {
    if (!FeatOn(FeatSelfOnly)) return YES;
    if (!obj) return YES;
    uint64_t me = tt_myUid();
    if (!me) return YES;
    uint64_t uid = 0;
    for (NSString *k in @[@"uid", @"userId", @"uid64", @"userID", @"targetUid"]) {
        @try {
            id v = [obj valueForKey:k];
            if ([v respondsToSelector:@selector(unsignedLongLongValue)]) {
                uint64_t x = [v unsignedLongLongValue];
                if (x) { uid = x; break; }
            }
        } @catch (NSException *e) {}
    }
    if (!uid) return YES;
    return (uid == me);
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
        if (FeatOn(feat) && TTModelIsSelf(self)) {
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
        if (FeatOn(feat) && TTModelIsSelf(self)) {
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
        if (FeatOn(feat) && TTModelIsSelf(self) && FakeInt(k) > 0) return YES;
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
        if (FeatOn(feat) && TTModelIsSelf(self) && FakeInt(k) > 0) return YES;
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
        if (FeatOn(feat) && TTModelIsSelf(self)) {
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
        // 会员标识等级：直接跟外观页的「会员等级 1-8」走，不再受伪装开关影响
        {
            SEL vs = sel_registerName("vipLevel");
            Method vm = NULL;
            if (OwnMethod(u, vs, &vm) && !MethodTaken(vm, @"-[TTUGCUserInfo vipLevel] → 会员等级")) {
                method_setImplementation(vm, imp_implementationWithBlock(^uint32_t(id self) {
                    if (gLookMember >= 1) return (uint32_t)LookMemberLv();
                    if (FeatOn(FeatProfileFake)) {
                        NSInteger v = FakeInt(@"ttvc_fake_vip");
                        if (v > 0) return (uint32_t)v;
                    }
                    return (uint32_t)0;
                }));
                gFeatHook[FeatProfileFake]++;
            }
        }
        InstallFakeStr(u, "nickName",       @"ttvc_fake_nick",   FeatProfileFake);
        InstallFakeStr(u, "signature",      @"ttvc_fake_sign",   FeatProfileFake);
        // TT号 / ID：v26 用专用 hook —— 我的页 user model 常读不到 uid，
        // 走 InstallFakeStr 的 TTModelIsSelf 会被挡掉；这里只认 gLookSelfCtx（仅自己可见）。
        for (NSString *snObj in @[@"account", @"displayAccount"]) {
            const char *sn = [snObj UTF8String];
            SEL sel = sel_registerName(sn);
            Method m = NULL;
            if (!OwnMethod(u, sel, &m)) continue;
            NSString *tag = [NSString stringWithFormat:@"-[TTUGCUserInfo %@] → TT号", snObj];
            if (MethodTaken(m, tag)) continue;
            IMP orig = method_getImplementation(m);
            SEL capturedSel = sel;
            method_setImplementation(m, imp_implementationWithBlock(^id(id self) {
                if (gFakeID.length && FeatOn(FeatProfileFake) &&
                    (!FeatOn(FeatSelfOnly) || gLookSelfCtx)) return gFakeID;
                return ((id (*)(id, SEL))orig)(self, capturedSel);
            }));
            gHookOK++;
            gFeatHook[FeatProfileFake]++;
        }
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
static NSInteger gLookMemberLevel;   // 会员标识等级 1..8（包内 lv1-8 官方图标）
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
static IMP gOrigImageNamedTrait;     // 原始 +[UIImage imageNamed:inBundle:compatibleWithTraitCollection:]
static NSUInteger gLookTextHits;

// v26：外观伪装的「仅自己可见」上下文。
// 图标替换(+imageNamed:)与状态位hook没有 view 上下文，没法走 TTVIsSelfView，
// 由 0.4s ticker 根据顶层控制器判断一次写到这里；默认 YES 避免首帧不生效。
static BOOL gLookSelfCtx = YES;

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
    gLookMemberLevel = [u integerForKey:@"ttvc_look_member_level"];
    if (gLookMemberLevel < 1) gLookMemberLevel = 8;
    if (gLookMemberLevel > 8) gLookMemberLevel = 8;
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
__attribute__((unused)) static UIImage *LookBadge(NSString *title, NSInteger style) {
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

// 全部用 TT 安装包里的真图，取不到就返回 nil（宁可不显示，也不画假的）：
//   超级玩家 / SVIP / 年费 SVIP → ic_profile_superplayer_lv1..8
//   贵族 → noble_1..9 / big_noble_1..9
//   神秘人 → ic_mysterymen_medal
static NSInteger LookMemberLv(void) {
    NSInteger lv = gLookMemberLevel;
    if (lv < 1) lv = 1;
    if (lv > 8) lv = 8;
    return lv;
}

static UIImage *LookMemberImage(void) {
    if (gLookMember <= 0) return nil;
    return LookRealImage([NSString stringWithFormat:@"ic_profile_superplayer_lv%ld", (long)LookMemberLv()]);
}

static UIImage *LookNobleImage(void) {
    if (gLookNoble <= 0) return nil;
    NSInteger lv = gLookNoble > 9 ? 9 : gLookNoble;
    return LookRealImage([NSString stringWithFormat:@"noble_%ld", (long)lv]);
}

static UIImage *LookMysteryImage(void) {
    if (!gLookMystery) return nil;
    return LookRealImage(@"ic_mysterymen_medal");
}

/// 文本替换：只认非常具体的文案，避免误伤别的倒计时 / 数字
static NSString *LookRewriteText(NSString *text) {
    // v26 仅自己可见：别人主页的文案保持官方原文
    if (FeatOn(FeatSelfOnly) && !gLookSelfCtx) return text;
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
    // v20：用户明确不要「徽章浮层 / 贵族卡浮层」这两块自绘兜底，这里永久关闭。
    // 主页该显示什么，全交给 TT 自己的视图 + 官方图标。
    gLookChip = NO;
    gLookCard = NO;
    ShowLookView(NO);
}

#pragma mark 外观 hook：图片替换 + 状态位

static NSUInteger gImgSwapHits;

static NSString *TTVImageTarget(NSString *name) {
    // v26 仅自己可见：正在看别人主页时，图标一律不替换
    if (FeatOn(FeatSelfOnly) && !gLookSelfCtx) return nil;
    if (!gLookTextOn || !name.length || name.length >= 64) return nil;
    NSString *n = [name lowercaseString];
    NSString *target = nil;
    NSInteger lv = LookMemberLv();

    if (gLookMember >= 1) {
        // 个人主页那块会员标识：超级玩家 / SVIP / 年费 SVIP 都请求同一个槽位，
        // 包内只有 ic_profile_superplayer_lv1..8 这 8 张真图（ic_profile_svip_lv* 是下载资源，
        // 本地没有），所以统一按「等级对等级」映射，绝不再用普通 VIP 那张冒充 SVIP。
        if ([n hasPrefix:@"ic_profile_superplayer_lv"] ||
            [n hasPrefix:@"ic_profile_svip_lv"] ||
            [n isEqualToString:@"ic_profile_superplayer_no"] ||
            [n hasPrefix:@"img_personal_info_vip_lv"]) {
            target = [NSString stringWithFormat:@"ic_profile_superplayer_lv%ld", (long)lv];
        }
        // 房间 / 公屏 / 麦位名牌上的会员等级条：同样等级对等级
        else if ([n hasPrefix:@"img_room_vip_lv"]) {
            target = [NSString stringWithFormat:@"img_room_vip_lv%ld", (long)lv];
        }
        else if ([n hasPrefix:@"img_room_public_screen_vip_lv"]) {
            target = [NSString stringWithFormat:@"img_room_public_screen_vip_lv%ld", (long)lv];
        }
        else if ([n hasPrefix:@"ic_entertainmentroom_seat_name_vip_lv"] && lv >= 3 &&
                 ![n containsString:@"_bg"] && ![n containsString:@"_diamond"]) {
            target = [NSString stringWithFormat:@"ic_entertainmentroom_seat_name_vip_lv%ld", (long)lv];
        }
        else if ([n hasPrefix:@"img_entertainmentroom_seat_name_vip_lv"] && lv <= 2 &&
                 ![n containsString:@"_bg"] && ![n containsString:@"_diamond"]) {
            target = [NSString stringWithFormat:@"img_entertainmentroom_seat_name_vip_lv%ld", (long)lv];
        }
    }

    if (!target.length && gLookNoble > 0) {
        NSInteger nl = gLookNoble > 9 ? 9 : gLookNoble;
        if ([n hasPrefix:@"big_noble_"]) {
            target = [NSString stringWithFormat:@"big_noble_%ld", (long)nl];
        } else if ([n hasPrefix:@"noble_"]) {
            target = [NSString stringWithFormat:@"noble_%ld", (long)nl];
        }
    }

    if (!target.length && gLookMystery && [n containsString:@"mystery"]) {
        if ([n containsString:@"medal"])      target = @"ic_mysterymen_medal";
        else if ([n containsString:@"card"])  target = @"ic_mysterymen_personal_card";
        else if ([n containsString:@"person"])target = @"img_mysterymen_person";
        else if ([n containsString:@"title"]) target = @"img_mysterymen_personal_title";
        else if ([n containsString:@"head"])  target = @"head_mysterymen";
    }

    if (target.length && ![target.lowercaseString isEqualToString:n]) return target;
    return nil;
}

static id TTVImageNamed(id self, SEL _cmd, NSString *name) {
    // 不是「用自己画的图盖掉 TT 的图」，而是把 TT 的图标名换成 TT 自己的另一张图：
    // 未开通 → 已开通、低等级 → 目标等级。主屏、个人卡、房间公屏、麦位上的尺寸与样式跟原生完全一致。
    NSString *target = TTVImageTarget(name);
    if (target.length) {
        UIImage *img = LookRealImage(target);
        if (img) {
            gImgSwapHits++;
            if (gImgSwapHits <= 16) TLog(ChLook, @"图标 %@ → %@", name, target);
            return img;
        }
    }
    return ((id (*)(id, SEL, NSString *))gOrigImageNamed)(self, _cmd, name);
}

// Swift / 新代码大量走 imageNamed:inBundle:compatibleWithTraitCollection:，
// 只挂 imageNamed: 会漏掉一整条路径 —— 这就是之前「主页还是没换成 TT 图标」的主因。
static id TTVImageNamedTrait(id self, SEL _cmd, NSString *name, NSBundle *bundle,
                             UITraitCollection *tc) {
    NSString *target = TTVImageTarget(name);
    if (target.length) {
        UIImage *img = LookRealImage(target);
        if (img) {
            gImgSwapHits++;
            if (gImgSwapHits <= 16) TLog(ChLook, @"图标(inBundle) %@ → %@", name, target);
            return img;
        }
    }
    if (gOrigImageNamedTrait) {
        return ((id (*)(id, SEL, NSString *, NSBundle *, UITraitCollection *))gOrigImageNamedTrait)
                    (self, _cmd, name, bundle, tc);
    }
    return nil;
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
        // v26 仅自己可见：别人主页的状态位保持官方真实值
        if (FeatOn(FeatSelfOnly) && !gLookSelfCtx)
            return ((BOOL (*)(id, SEL))orig)(self, sel);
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
        // v26 仅自己可见：别人主页的数值位保持官方真实值
        if (FeatOn(FeatSelfOnly) && !gLookSelfCtx)
            return ((uint64_t (*)(id, SEL))orig)(self, sel);
        uint64_t v = want ? want() : 0;
        if (v) return v;
        return ((uint64_t (*)(id, SEL))orig)(self, sel);
    }));
    gHookOK++;
}

// v26 功能4：带一个 id 参数的 BOOL hook（给 ConversationService 的名字颜色状态位用）。
// 只有开 SVIP 且当前是自己的页面时才返回 YES，让官方自己画金色渐变昵称。
static void InstallFakeBoolArg1(Class c, const char *selName, BOOL (^want)(void)) {
    if (!c || !selName) { gHookMiss++; return; }
    SEL sel = sel_registerName(selName);
    Method m = NULL;
    if (!OwnMethod(c, sel, &m)) { gHookMiss++; return; }
    NSString *tag = [NSString stringWithFormat:@"-[%@ %s] → 名字颜色",
                     [NSString stringWithUTF8String:class_getName(c)], selName];
    if (MethodTaken(m, tag)) return;
    IMP orig = method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^BOOL(id self, id arg) {
        if (FeatOn(FeatSelfOnly) && !gLookSelfCtx)
            return ((BOOL (*)(id, SEL, id))orig)(self, sel, arg);
        if (want && want()) return YES;
        return ((BOOL (*)(id, SEL, id))orig)(self, sel, arg);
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
        InstallFakeU64(lv, "spLevel", ^uint64_t { return gLookMember >= 1 ? (uint64_t)LookMemberLv() : 0; });
    } else gHookMiss++;

    Class sp = objc_getClass("TTSuperPlayer");
    if (sp) {
        InstallFakeBool(sp, "isSuperPlayerActive", ^BOOL { return gLookMember >= 1; });
        InstallFakeBool(sp, "isYearMembership", ^BOOL { return gLookMember == TTMemberYearSVIP; });
        InstallFakeU64(sp, "getVipStatus", ^uint64_t { return gLookMember >= 1 ? 1 : 0; });
        InstallFakeU64(sp, "getLevel", ^uint64_t { return gLookMember >= 1 ? (uint64_t)LookMemberLv() : 0; });
        InstallFakeU64(sp, "getEntryStatus", ^uint64_t { return gLookMember >= 1 ? 1 : 0; });
    }

    // 贵族：等级 / 贵族值 / 可见
    Class ni = objc_getClass("TTNobilityInfo");
    if (ni) {
        InstallFakeU64(ni, "level", ^uint64_t { return gLookNoble > 0 ? (uint64_t)gLookNoble : 0; });
        InstallFakeU64(ni, "value", ^uint64_t { return gLookNoble > 0 ? (uint64_t)gLookNobleValue : 0; });
        InstallFakeU64(ni, "keepValue", ^uint64_t { return gLookNoble > 0 ? (uint64_t)gLookNobleValue : 0; });
        InstallFakeBool(ni, "visible", ^BOOL { return gLookNoble > 0; });
        // Swift 侧有的地方读 fLevel（float）和 infoVersion（>0 才认为有数据），
        // 这两个类型不是标准的 unsigned long long，直接手动挂。
        {
            SEL fs = sel_registerName("fLevel");
            Method fm = NULL;
            if (OwnMethod(ni, fs, &fm)) {
                IMP origF = method_getImplementation(fm);   // v26：先存原始 IMP，避免自递归
                method_setImplementation(fm, imp_implementationWithBlock(^float(id self) {
                    if (FeatOn(FeatSelfOnly) && !gLookSelfCtx)
                        return ((float (*)(id, SEL))origF)(self, fs);
                    return gLookNoble > 0 ? (float)gLookNoble : 0.0f;
                }));
                gHookOK++;
            }
            SEL is = sel_registerName("infoVersion");
            Method im = NULL;
            if (OwnMethod(ni, is, &im)) {
                IMP origI = method_getImplementation(im);
                method_setImplementation(im, imp_implementationWithBlock(^uint32_t(id self) {
                    if (FeatOn(FeatSelfOnly) && !gLookSelfCtx)
                        return ((uint32_t (*)(id, SEL))origI)(self, is);
                    return gLookNoble > 0 ? 1u : 0u;
                }));
                gHookOK++;
            }
        }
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

    // v26 功能5：贵族特权联动点亮 —— 本地贵族等级 >= 特权项等级时，isVisible 返回 YES。
    // 特权宫格每个 TTNobilityPrivilege 对应一个 fLevel；官方按 isVisible 决定「已开启/未开启」。
    Class np = objc_getClass("TTNobilityPrivilege");
    if (np) {
        SEL vis = sel_registerName("isVisible");
        Method vm = NULL;
        if (OwnMethod(np, vis, &vm)) {
            NSString *tag = @"-[TTNobilityPrivilege isVisible] → 特权联动点亮";
            if (!MethodTaken(vm, tag)) {
                IMP orig = method_getImplementation(vm);
                method_setImplementation(vm, imp_implementationWithBlock(^BOOL(id self) {
                    if (FeatOn(FeatSelfOnly) && !gLookSelfCtx)
                        return ((BOOL (*)(id, SEL))orig)(self, vis);
                    if (gLookNoble > 0) {
                        // 取这一项对应的等级：fLevel 优先，读不到就当 1
                        NSInteger itemLv = 1;
                        @try {
                            SEL fs = sel_registerName("fLevel");
                            if ([self respondsToSelector:fs]) {
                                float fl = ((float (*)(id, SEL))objc_msgSend)(self, fs);
                                if (fl > 0) itemLv = (NSInteger)(fl + 0.5f);
                            }
                        } @catch (NSException *e) {}
                        if (itemLv <= gLookNoble) return YES;
                    }
                    return ((BOOL (*)(id, SEL))orig)(self, vis);
                }));
                gHookOK++;
            }
        }
    }

    // v26 功能4a：SVIP 挚友墙权限图标 —— 让官方按 SVIP 状态自己画锁/SVIP 图标
    Class tp = objc_getClass("TTSuperPlayer");
    if (tp) {
        // getMySvipFellowVisible：Q 类型，非 0 = 已授权可见（挚友墙 SVIP 图标出现的前置）
        SEL gv = sel_registerName("getMySvipFellowVisible");
        Method gvm = NULL;
        if (OwnMethod(tp, gv, &gvm)) {
            NSString *tag = @"-[TTSuperPlayer getMySvipFellowVisible] → SVIP挚友墙";
            if (!MethodTaken(gvm, tag)) {
                IMP orig = method_getImplementation(gvm);
                method_setImplementation(gvm, imp_implementationWithBlock(^uint64_t(id self) {
                    if (FeatOn(FeatSelfOnly) && !gLookSelfCtx)
                        return ((uint64_t (*)(id, SEL))orig)(self, gv);
                    if (gLookMember == TTMemberSVIP || gLookMember == TTMemberYearSVIP) return 1;
                    return ((uint64_t (*)(id, SEL))orig)(self, gv);
                }));
                gHookOK++;
            }
        }
    }

    // v26 功能4b：SVIP 昵称金色 —— 名字颜色状态位（SVIP 及以上才染金）
    Class cs = objc_getClass("ConversationService");
    if (cs) {
        BOOL (^gold)(void) = ^BOOL { return gLookMember == TTMemberSVIP || gLookMember == TTMemberYearSVIP; };
        InstallFakeBoolArg1(cs, "getNameColorStateWithAccount:", gold);
        InstallFakeBoolArg1(cs, "getNameColorStateWithInfo:", gold);
    }

    // 图标按名替换（SVIP / 超级玩家 / 贵族 / 神秘人）
    Class img = objc_getClass("UIImage");
    Method m = img ? class_getClassMethod(img, @selector(imageNamed:)) : NULL;
    if (m) {
        gOrigImageNamed = (IMP)method_getImplementation(m);
        method_setImplementation(m, (IMP)TTVImageNamed);
        gHookOK++;
    } else gHookMiss++;

    // 第二条路径：Swift 的 UIImage(named:in:compatibleWith:)
    SEL traitSel = sel_registerName("imageNamed:inBundle:compatibleWithTraitCollection:");
    Method tm = img ? class_getClassMethod(img, traitSel) : NULL;
    if (tm) {
        gOrigImageNamedTrait = (IMP)method_getImplementation(tm);
        method_setImplementation(tm, (IMP)TTVImageNamedTrait);
        gHookOK++;
        TLog(ChLook, @"图标 hook：imageNamed: + inBundle:compatibleWithTraitCollection:");
    } else {
        gHookMiss++;
    }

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
            // v20：以前这里被 FeatProfileFake（主页数据伪装）挡着，
            // 只要那个开关没开，贵族等级开多高页面都不显示贵族位。
            // 现在只看「贵族称号是否开启了」。
            if (gLookNoble <= 0) return nil;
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


// v21：TT 的 accessibilityIdentifier 常量值可能是 idCoinBalanceText、
// coin_balance_text、my.profile.coin.text 这几种形态，直接 containsString:@"coinbalance"
// 会漏掉带下划线/点号的写法。统一去掉分隔符再小写，匹配就稳了。
static NSString *TTVNorm(NSString *str) {
    if (!str.length) return @"";
    NSString *l = [str lowercaseString];
    NSMutableString *m = [NSMutableString stringWithCapacity:l.length];
    for (NSUInteger i = 0; i < l.length; i++) {
        unichar c = [l characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) [m appendFormat:@"%C", c];
    }
    return m;
}

// 保留原文本的数字前缀："ID 337690031" + 新值 → "ID 新值"；纯数字则整体换掉。
static NSString *TTVKeepAffix(NSString *orig, NSString *val) {
    if (!val.length) return orig;
    if (![orig isKindOfClass:[NSString class]] || orig.length == 0) return val;
    NSRange r = [orig rangeOfCharacterFromSet:[NSCharacterSet decimalDigitCharacterSet]];
    if (r.location == NSNotFound) return val;
    NSString *head = [orig substringToIndex:r.location];
    if (head.length > 6) return val;   // 前缀太长，不像 "ID "，整体替换更安全
    return [head stringByAppendingString:val];
}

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
// 判断这个控件画的是不是「我」：顺着 responder 链找控制器，取它的用户模型比 uid。
// v23：加了「关注按钮」这个铁证 —— 别人的主页顶部一定有关注/已关注按钮，自己没有。
static BOOL TTVIsSelfView(UIView *v) {
    if (!FeatOn(FeatSelfOnly)) return YES;      // 开关关掉 = 不限制，糊涂账按「是我」处理
    uint64_t sMe = tt_myUid();                  // 每次都现取，不缓存 0
    UIResponder *r = v;
    for (int i = 0; i < 18 && r; i++) {
        if ([r isKindOfClass:[UIViewController class]]) {
            UIViewController *vc = (UIViewController *)r;
            // 个人中心 = 一定是我
            if ([NSStringFromClass([vc class]) containsString:@"PersonalCenter"]) return YES;
            for (NSString *k in @[@"userInfo", @"user", @"userModel", @"model",
                                  @"profileModel", @"info", @"playerInfo"]) {
                id o = nil;
                @try { o = [vc valueForKey:k]; } @catch (NSException *e) { o = nil; }
                if (!o || [o isKindOfClass:[NSNull class]]) continue;
                uint64_t uid = 0;
                @try {
                    id u = [o valueForKey:@"uid"];
                    if ([u respondsToSelector:@selector(unsignedLongLongValue)])
                        uid = [u unsignedLongLongValue];
                } @catch (NSException *e) { uid = 0; }
                if (uid) return (!sMe || uid == sMe);
            }
        }
        r = r.nextResponder;
    }
    return YES;
}

// v26：运行时问 TT 要「我的页余额控件」的真实 accessibilityIdentifier。
// TTSCHomeMyProfileIds 的四个类方法返回的就是这些 id（字符串不在包里，运行时才拼出来），
// 拿它们精确匹配，比猜 "coinbalance" 之类的子串可靠得多。
static NSArray *gWalletCoinIds, *gWalletDiamondIds;
static void TTVLoadWalletIdentifiers(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    NSMutableArray *coins = [NSMutableArray array], *diamonds = [NSMutableArray array];
    Class ids = objc_getClass("TTSCHomeMyProfileIds");
    if (ids) {
        for (NSString *m in @[@"idCoinBalance", @"idCoinBalanceText"])
            @try { id s = [ids performSelector:NSSelectorFromString(m)];
                   if ([s isKindOfClass:[NSString class]] && [s length]) [coins addObject:[s lowercaseString]]; }
            @catch (NSException *e) {}
        for (NSString *m in @[@"idDiamondBalance", @"idDiamondBalanceText"])
            @try { id s = [ids performSelector:NSSelectorFromString(m)];
                   if ([s isKindOfClass:[NSString class]] && [s length]) [diamonds addObject:[s lowercaseString]]; }
            @catch (NSException *e) {}
    }
    gWalletCoinIds = coins;
    gWalletDiamondIds = diamonds;
    TLog(ChProfile, @"我的页余额控件 ID：T豆=%@ 红钻=%@", coins, diamonds);
}

static NSString *LookByIdentifier(UIView *v, NSString *text) {
    if (!v) return nil;
    NSString *ident = nil;
    @try { ident = v.accessibilityIdentifier; } @catch (NSException *e) { return nil; }
    if (!ident.length) return nil;
    NSString *l = TTVNorm(ident);

    // 钱包的 T豆 / 红钻：跟「伪装」总开关无关，改了钱包就必须在我的页顶部看到
    if ([l containsString:@"coinbalancetext"] || [l isEqualToString:@"idcoinbalance"] ||
        [gWalletCoinIds containsObject:l]) {
        return FmtNum(WalletCoins());
    }
    if ([l containsString:@"diamondbalancetext"] || [l isEqualToString:@"iddiamondbalance"] ||
        [gWalletDiamondIds containsObject:l]) {
        return FmtNum(WalletDiamond());
    }
    // 自定义 TT 号：只要填了就生效（v26：放宽匹配，兼容 idaccount / usercode / ttid）
    if ([l containsString:@"userid"] || [l containsString:@"ttid"] ||
        ([l containsString:@"account"] && ![l containsString:@"coin"])) {
        return gFakeID.length ? gFakeID : nil;
    }

    if (!gFeat[FeatProfileFake]) return nil;
    // 只改「自己」的页面：别人的主页上也有 idFollowersCount 这些 ID，
    // 不判断主体的话会把别人的真实数据也盖掉。
    if (!TTVIsSelfView(v)) return nil;

    // 右上角「N 人看过我」徽标 / 访客卡总数
    if ([l containsString:@"visitorscount"] || [l containsString:@"visitorstotal"] ||
        [l containsString:@"visitorcardtotal"] || [l containsString:@"visitcount"] ||
        [l containsString:@"visitedcount"]) {
        if (gFakeVisitors >= 0) return [NSString stringWithFormat:@"%ld", (long)gFakeVisitors];
        return nil;
    }
    // 未读 / 新访客
    if ([l containsString:@"visitorcardchange"] || [l containsString:@"newvisitor"] ||
        [l containsString:@"unreadvisitor"] || [l containsString:@"visitornew"]) {
        if (gFakeNewVis >= 0) return [NSString stringWithFormat:@"%ld", (long)gFakeNewVis];
        return nil;
    }
    if (!PureDigits(text)) return nil;   // 只在原文本是纯数字时替换，避免吃掉“粉丝”这类后缀

    NSInteger v2 = -1;
    if ([l containsString:@"visitors"]) {
        v2 = gFakeVisitors;
    } else if ([l containsString:@"followerscount"] || [l containsString:@"idfollowers"]) {
        v2 = FakeInt(@"ttvc_fake_fans");
    } else if ([l containsString:@"followingcount"] || [l containsString:@"idfollowing"]) {
        v2 = FakeInt(@"ttvc_fake_follow");
    } else if ([l containsString:@"likecount"] || [l containsString:@"likes"]) {
        v2 = FakeInt(@"ttvc_fake_likes");
    } else if ([l containsString:@"postcount"] || [l containsString:@"posts"]) {
        v2 = FakeInt(@"ttvc_fake_posts");
    }
    if (v2 < 0) return nil;
    return [NSString stringWithFormat:@"%ld", (long)v2];
}

/// 所有文本控件（UILabel / YYLabel / UITextView）共用的改写入口。
/// 主页用的是 YYLabel（富文本异步渲染），只 hook UILabel 的话主页数字永远改不到，
/// 这就是「主页访客数不显示、点进二级页才显示」的真正原因。
static NSArray<NSString *> *ProfanityWords(void) {
    static NSArray *w;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        w = [@[@"傻逼", @"傻b", @"傻B", @"煞笔", @"沙比", @"妈的", @"他妈", @"操你", @"草你",
               @"日你", @"尼玛", @"你妈", @"狗日", @"贱人", @"婊子", @"杂种", @"滚你妈",
               @"cnm", @"nmsl", @"fuck", @"shit", @"去死", @"弄死你", @"狗东西", @"废物",
               @"脑残", @"智障"] copy];
    });
    return w;
}

static BOOL ProfanityHit(NSString *text) {
    if (text.length == 0 || text.length > 80) return NO;
    NSString *low = [text lowercaseString];
    for (NSString *w in ProfanityWords()) {
        if ([low containsString:[w lowercaseString]]) return YES;
    }
    return NO;
}

static NSUInteger gProfaneHit;

// v21：检测到脏话就地处理 —— 这条消息在本地不渲染（等于屏蔽），并写进日志清单。
// 说明：TT 的举报入口是 H5 表单，客户端没有可直接调用的举报接口，
// 所以这里做的是「本地屏蔽 + 留证」，不会拿你的账号去批量提交举报。
static NSString *TTVProfanityFilter(id self, NSString *text) {
    if (!FeatOn(FeatAutoReport)) return text;
    if (!ProfanityHit(text)) return text;
    gProfaneHit++;
    if (gProfaneHit <= 40) {
        TLog(ChKeyword, @"脏话已本地屏蔽 #%lu：%@", (unsigned long)gProfaneHit,
             text.length > 30 ? [[text substringToIndex:30] stringByAppendingString:@"…"] : text);
    }
    return @"";
}

static NSString *TTVRewriteTextFor(id self, NSString *text) {
    if (text.length) {
        NSString *pf = TTVProfanityFilter(self, text);
        if (!pf.length) return @"";
    }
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

// ==================== v28：底部 Tab 栏液态玻璃背景（图标 / 切换完全不变） ====================
// 系统原生方案：玻璃层作为 UIVisualEffectView 插在 TabBar 的系统背景之上、图标按钮之下(index 1)，
// 图标与文字是系统 UITabBarButton 画的，位于玻璃层之上，选中切换走官方 appearance，一概不碰。
// iOS 26+ 用官方 UIGlassEffect；低于 26 自动降级为系统磨砂 UIBlurEffect。
// v28：独立 ChGlass 日志通道 + 诊断按钮 + 兜底 hook(UITabBar) + 周期扫描，出问题看日志即可定位。

static char kTTVTabGlassMark;   // associated-object key：标记玻璃层，保证幂等
static const NSInteger kTTVTabGlassTag = 2801;

// 当前系统里到底能不能拿到原生玻璃类（诊断用，避免重复判断）
static BOOL TTVHasNativeGlass(void) { return NSClassFromString(@"UIGlassEffect") != nil; }

static NSString *TTVIOSVer(void) {
    @try {
        if ([[UIDevice currentDevice] respondsToSelector:@selector(systemVersion)])
            return [UIDevice currentDevice].systemVersion;
    } @catch (NSException *e) {}
    return @"?";
}

// v30：实际用的是哪种玻璃（诊断用，避免重复探测日志）
static NSString *gTTVGlassHow = @"未创建";

// 运行时创建玻璃效果对象。用 NSClassFromString / objc_msgSend，避免编译期依赖 iOS 26 SDK。
// v30：按「+effectWithStyle: → -initWithStyle: → -init」依次探测，并用 KVC 兜底 style。
// 之前只试 -initWithStyle:/init，日志显示 initWithStyle: 不可用、裸 init 得到的对象没有样式，
// 渲染出来等同无效果 —— 这也是「看着还是官方白底」的原因之一。
static UIVisualEffect *TTVTabGlassEffect(void) {
    UIVisualEffect *eff = nil;
    Class G = NSClassFromString(@"UIGlassEffect");
    TLog(ChGlass, @"创建玻璃：iOS %@ · UIGlassEffect 类 %@", TTVIOSVer(), G ? @"存在" : @"不存在(将降级)");
    if (G) {
        @try {
            // ① 官方工厂方法 +effectWithStyle:（UIGlassEffectStyleRegular = 0）
            SEL fsel = sel_registerName("effectWithStyle:");
            if (class_getClassMethod(G, fsel)) {
                eff = ((id (*)(id, SEL, NSInteger))objc_msgSend)((id)G, fsel, 0);
                if (eff) gTTVGlassHow = @"原生玻璃(effectWithStyle:0)";
                TLog(ChGlass, @"  +effectWithStyle: 可用 → %@", eff ? @"成功" : @"返回nil");
            } else {
                TLog(ChGlass, @"  +effectWithStyle: 不可用");
            }
            // ② 指定初始化器 -initWithStyle:
            if (!eff) {
                SEL isel = sel_registerName("initWithStyle:");
                if (class_getInstanceMethod(G, isel)) {
                    eff = ((id (*)(id, SEL, NSInteger))objc_msgSend)([G alloc], isel, 0);
                    if (eff) gTTVGlassHow = @"原生玻璃(initWithStyle:0)";
                }
            }
            // ③ 裸 init，再用 KVC 补 style（部分系统只暴露属性、不暴露 initWithStyle:）
            if (!eff) {
                eff = ((id (*)(id, SEL))objc_msgSend)([G alloc], @selector(init));
                if (eff) gTTVGlassHow = @"原生玻璃(init+KVC)";
            }
            if (eff) {
                for (NSString *k in @[@"style", @"glassStyle"]) {
                    @try { [eff setValue:@(0) forKey:k]; } @catch (NSException *e) {}
                }
                @try { [eff setValue:@(NO) forKey:@"interactive"]; } @catch (NSException *e) {}
            }
        } @catch (NSException *e) {
            TLog(ChGlass, @"UIGlassEffect 创建异常，降级磨砂：%@", e.reason);
            eff = nil;
        }
    }
    if (!eff) {
        // iOS 26 以下 / 创建失败：磨砂近似（min deployment 13.0，公开枚举直接用）
        eff = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
        gTTVGlassHow = @"磨砂降级(非真液态)";
    }
    TLog(ChGlass, @"  最终效果：%@（%@）", gTTVGlassHow, NSStringFromClass([eff class]));
    return eff;
}

// v30：判断某视图内部是否「装了可点的按钮」——用于避免把按钮容器当系统白底隐藏掉。
// 只看 UIControl / 类名含 Button，不把 UIImageView（背景图）算进去，
// 否则 _UIBarBackground 里的背景图会让我们不敢隐藏，白底又留下来了。
static BOOL TTVHasControlInside(UIView *v, int depth) {
    if (!v || depth > 4) return NO;
    for (UIView *s in v.subviews) {
        if ([s isKindOfClass:[UIControl class]]) return YES;
        const char *cn = object_getClassName(s);
        if (cn && strstr(cn, "Button")) return YES;
        if (TTVHasControlInside(s, depth + 1)) return YES;
    }
    return NO;
}

// v29 修复：只认「底栏本身」，绝不碰它的子视图。
// v28 用「类名含 tabbar」模糊匹配，把 UITabBarButton / UITabBarSwappableImageView /
// UITabBarButtonLabel（图标和文字）全当成底栏，往里塞玻璃 → 底栏整条发白。
// 真正底栏是 UITabBar 子类（TTTabbar 亦是其子类）；额外只按「精确类名」兜底。
static BOOL TTVIsTabBarLike(UIView *v) {
    if (!v) return NO;
    if ([v isKindOfClass:[UITabBar class]]) return YES;
    const char *cn = object_getClassName(v);
    static const char *exact[] = {"_TtC13HomeComponent8TTTabbar", "TTTabbar"};
    for (int i = 0; i < 2; i++) if (cn && strcmp(cn, exact[i]) == 0) return YES;
    return NO;
}

// v29：清理 v28 误插进图标/文字子视图里的残留玻璃层（升级用户第一次启动时）。
static NSInteger gStrayCleaned = 0;
static void TTVClearStrayGlassInTree(UIView *v) {
    if (!v) return;
    NSArray *subs = [v.subviews copy];
    BOOL hostIsBar = TTVIsTabBarLike(v);
    for (UIView *s in subs) {
        if (s.tag == kTTVTabGlassTag && !hostIsBar) {
            [s removeFromSuperview];
            objc_setAssociatedObject(v, &kTTVTabGlassMark, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            gStrayCleaned++;
            if (gStrayCleaned <= 6)
                TLog(ChGlass, @"清理 v28 误插玻璃：宿主=%@", NSStringFromClass([v class]));
        }
    }
    for (UIView *s in subs) TTVClearStrayGlassInTree(s);
}

// v31：悬浮玻璃几何。对照真机参考（iOS 26 微信液态 Tab 栏）：
// 岛体左右各缩 12、上下各缩 4，圆角取高度一半（真正的胶囊，不是 22 的方片），
// 玻璃本体几乎无色 —— 只靠系统玻璃材质去折射下方内容，不靠任何彩色渐变。
static CGRect TTVGlassFloatRect(UIView *bar) {
    CGRect b = bar.bounds;
    CGFloat safeBottom = 0;
    if (@available(iOS 11.0, *)) safeBottom = bar.safeAreaInsets.bottom;
    CGFloat contentH = b.size.height - safeBottom;
    if (contentH < 40) contentH = b.size.height;
    CGFloat side = 12;
    CGFloat topPad = 4;
    CGFloat bottomPad = 4;
    CGFloat h = contentH - topPad - bottomPad;
    if (h < 36) { h = contentH; topPad = 0; bottomPad = 0; }
    return CGRectMake(b.origin.x + side, b.origin.y + topPad,
                      b.size.width - side * 2, h);
}

static char kTTVBarBakKey;   // v30：记录被我们改过的系统背景，关开关时原样还原

// v30：真正把系统白色实底让出来，玻璃才有东西可透。
// 之前只按类名 strstr("BarBackground") 找，TT 的底栏是自定义 UITabBar，
// 白底往往是普通 UIView 或 bar 自身 backgroundColor，所以一层都没隐藏掉 —— 玻璃底下是纯白，看着就是白条。
// 规则：① bar 自身底色置透明；② 类名含 Background 的子视图隐藏；
// ③ 不透明子视图只有在「内部没有按钮/文字/图片」时才隐藏，绝不连图标一起干掉。
static void TTVHideSystemBarBackground(UIView *bar, BOOL hide) {
    if (!bar) return;
    if (!hide) {
        NSDictionary *bak = objc_getAssociatedObject(bar, &kTTVBarBakKey);
        if (!bak) return;
        for (UIView *v in bak[@"hidden"]) v.hidden = NO;
        UIColor *c = bak[@"color"];
        if (c) bar.backgroundColor = c;
        objc_setAssociatedObject(bar, &kTTVBarBakKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        TLog(ChGlass, @"还原系统底色：%@（恢复 %lu 层）", NSStringFromClass([bar class]),
             (unsigned long)[(NSArray *)bak[@"hidden"] count]);
        return;
    }
    if (objc_getAssociatedObject(bar, &kTTVBarBakKey)) return;   // 已处理过，不重复
    NSMutableDictionary *bak = [NSMutableDictionary dictionary];
    NSMutableArray *hid = [NSMutableArray array];
    if (bar.backgroundColor && CGColorGetAlpha(bar.backgroundColor.CGColor) > 0.01) {
        bak[@"color"] = bar.backgroundColor;
        bar.backgroundColor = [UIColor clearColor];
    }
    for (UIView *s in [bar.subviews copy]) {
        if (!s || s.hidden) continue;
        if (s.tag >= kTTVTabGlassTag && s.tag <= kTTVTabGlassTag + 4) continue;   // 别动自己的岛
        const char *cn = object_getClassName(s);
        BOOL named = cn && (strstr(cn, "BarBackground") || strstr(cn, "barBackground"));
        BOOL opaque = s.backgroundColor && CGColorGetAlpha(s.backgroundColor.CGColor) > 0.5;
        if (TTVHasControlInside(s, 0)) continue;          // 里面有按钮 → 绝不能隐藏
        if (named || opaque) {
            s.hidden = YES;
            [hid addObject:s];
        }
    }
    bak[@"hidden"] = hid;
    objc_setAssociatedObject(bar, &kTTVBarBakKey, bak, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    TLog(ChGlass, @"隐藏系统底色：%@ 隐藏 %lu 层（类名含Background 或 不透明且无按钮）",
         NSStringFromClass([bar class]), (unsigned long)hid.count);
}

// v31：胶囊圆角跟随高度（圆角 = 高度/2），比固定 22 更像原生液态 Tab 栏
static void TTVSetIslandRadius(UIView *box, CGFloat r) {
    box.layer.cornerRadius = r;
    box.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:box.bounds cornerRadius:r].CGPath;
    for (UIView *s in box.subviews) {
        if (s.tag == kTTVTabGlassTag + 1 || s.tag == kTTVTabGlassTag + 2 ||
            s.tag == kTTVTabGlassTag + 3) s.layer.cornerRadius = r;
        else if (s.tag == kTTVTabGlassTag + 5) s.layer.cornerRadius = MAX(0, r - 0.5);
    }
}

// v32：岛体材质。玻璃的「液态」来自折射下方内容 —— 下方有内容才用近乎全透；
// 下方是纯白实底时，全透玻璃在白底上等于不存在（这就是「装了跟没装一样」的原因），
// 所以降级为中性浅灰（不带任何紫/蓝），配亮边 + 内圈暗线 + 投影，白底上也能看出是一块浮起的玻璃。
static void TTVSetIslandMaterial(UIView *box, BOOL hasBackdrop) {
    if (!box) return;
    for (UIView *s in box.subviews) {
        if (s.tag != kTTVTabGlassTag + 2) continue;
        UIColor *want = hasBackdrop ? [UIColor colorWithWhite:1.0 alpha:0.08]
                                    : [UIColor colorWithWhite:0.94 alpha:0.92];
        UIColor *cur = s.backgroundColor;
        if (cur && CGColorEqualToColor(cur.CGColor, want.CGColor)) continue;
        s.backgroundColor = want;
        {
            static NSInteger matLog = 0;
            if (matLog++ < 6)
                TLog(ChGlass, @"岛体材质：%@（%@）",
                     hasBackdrop ? @"近乎全透·真玻璃" : @"中性浅灰 0.94/0.92",
                     hasBackdrop ? @"玻璃下方有内容可折射" : @"下方纯白实底，全透会看不见");
        }
    }
}

// v31：选中态的玻璃胶囊（参考图里「消息」后面那块更亮的胶囊），跟随选中按钮滑动
static void TTVUpdateSelectionCapsule(UIView *bar, UIView *box) {
    UIView *cap = nil;
    for (UIView *s in box.subviews) if (s.tag == kTTVTabGlassTag + 4) { cap = s; break; }
    if (!cap) {
        cap = [[UIView alloc] initWithFrame:CGRectZero];
        cap.tag = kTTVTabGlassTag + 4;
        cap.userInteractionEnabled = NO;
        cap.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.26];
        cap.layer.borderWidth = 0.5;
        cap.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.55].CGColor;
        cap.layer.cornerCurve = kCACornerCurveContinuous;
        [box addSubview:cap];
    }
    NSMutableArray *btns = [NSMutableArray array];
    for (UIView *s in bar.subviews) {
        if (!s || s.tag == kTTVTabGlassTag) continue;
        const char *cn = object_getClassName(s);
        if (cn && strstr(cn, "TabBarButton")) [btns addObject:s];
    }
    if (btns.count == 0) {
        for (UIView *s in bar.subviews) {
            if (!s || s.tag == kTTVTabGlassTag) continue;
            if ([s isKindOfClass:[UIControl class]]) [btns addObject:s];
        }
    }
    if (btns.count == 0) { cap.hidden = YES; return; }
    [btns sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        return a.frame.origin.x < b.frame.origin.x ? NSOrderedAscending : NSOrderedDescending;
    }];
    UIView *sel = nil;
    NSInteger idx = -1;
    if ([bar isKindOfClass:[UITabBar class]]) {
        UITabBar *tb = (UITabBar *)bar;
        UITabBarItem *it = tb.selectedItem;
        if (it && [tb.items containsObject:it]) idx = (NSInteger)[tb.items indexOfObject:it];
    }
    if (idx >= 0 && idx < (NSInteger)btns.count) sel = btns[(NSUInteger)idx];
    if (!sel) for (UIView *b in btns) {
        if ([b isKindOfClass:[UIControl class]] && ((UIControl *)b).isSelected) { sel = b; break; }
    }
    if (!sel) { cap.hidden = YES; return; }
    CGRect bf = [box convertRect:sel.bounds fromView:sel];
    CGRect cf = CGRectInset(bf, 6, 5);
    if (cf.size.width < 20 || cf.size.height < 20) { cap.hidden = YES; return; }
    CGFloat cr = cf.size.height / 2.0;
    BOOL changed = !CGRectEqualToRect(cap.frame, cf) || fabs(cap.layer.cornerRadius - cr) > 0.5;
    cap.hidden = NO;
    cap.layer.cornerRadius = cr;
    if (changed) {
        if (cap.frame.size.width < 1) {
            cap.frame = cf;   // 首次直接落位，不做动画
        } else {
            [UIView animateWithDuration:0.26 delay:0
                                options:(UIViewAnimationOptionBeginFromCurrentState |
                                         UIViewAnimationOptionCurveEaseInOut)
                             animations:^{ cap.frame = cf; } completion:nil];
        }
    }
}

static char kTTVScrollBakKey;      // v31：滚动视图原始高度/inset/祖先裁切，便于还原
static char kTTVZOrderKey;         // v32：底栏原始 z 序（提层后可还原）
static NSInteger gTTVExtendOK = 0; // 0=未延伸 1=已延伸（诊断用）
static NSInteger gTTVUnclipN = 0;  // v32：解除的祖先裁切层数（诊断用）
static double gTTVExtendLast = 0;  // 上次扫描时间（节流，避免每帧全树遍历）

// v31：把页面滚动内容延伸到底栏之下 —— 这是「液态玻璃能看到折射」的唯一前提。
// 内容不延伸时，玻璃后面永远是页面白底，玻璃再真也只能是一块白板（这就是图2 的病根）。
// 只处理：宽度 ≥ 全屏85%、底边贴近底栏顶 ±24 的 UIScrollView，绝不碰底栏内部的滚动视图。
static void TTVRestoreExtendedContent(void) {
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
        NSInteger seen = 0;
        while (stack.count && seen < 4000) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            seen++;
            NSDictionary *bak = objc_getAssociatedObject(v, &kTTVScrollBakKey);
            if (bak && [v isKindOfClass:[UIScrollView class]]) {
                UIScrollView *sv = (UIScrollView *)v;
                CGRect f = sv.frame;
                f.size.height = [bak[@"h"] doubleValue];
                sv.frame = f;
                sv.contentInset = [bak[@"inset"] UIEdgeInsetsValue];
                sv.scrollIndicatorInsets = [bak[@"inset"] UIEdgeInsetsValue];
                for (NSDictionary *d in (NSArray *)bak[@"clips"]) {
                    UIView *cv = d[@"v"];
                    if (cv) cv.clipsToBounds = [d[@"c"] boolValue];
                }
                objc_setAssociatedObject(v, &kTTVScrollBakKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                TLog(ChGlass, @"内容延伸已还原：%@（恢复裁切 %lu 层）", NSStringFromClass([sv class]),
                     (unsigned long)[(NSArray *)bak[@"clips"] count]);
            }
            [stack addObjectsFromArray:v.subviews];

            NSDictionary *zb = objc_getAssociatedObject(v, &kTTVZOrderKey);
            if (zb) {
                UIView *bv = zb[@"v"];
                NSInteger oi = [zb[@"i"] integerValue];
                if (bv && bv.superview == v) {
                    NSInteger n = (NSInteger)v.subviews.count - 1;
                    if (oi < 0) oi = 0;
                    if (oi > n) oi = n;
                    [v insertSubview:bv atIndex:(NSUInteger)oi];
                }
                objc_setAssociatedObject(v, &kTTVZOrderKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
    }
    gTTVExtendOK = 0;
    gTTVUnclipN = 0;
    gTTVBackdrop = 0;
}

static void TTVExtendContentUnderBar(UIView *bar) {
    if (!bar) return;
    UIWindow *win = bar.window;
    if (!win) return;
    if (!FeatOn(FeatTabGlass)) { TTVRestoreExtendedContent(); return; }
    CGRect barWin = [bar convertRect:bar.bounds toView:win];
    CGFloat winH = win.bounds.size.height;
    CGFloat winW = win.bounds.size.width;
    if (barWin.origin.y < winH * 0.45) return;

    // 节流：已经延伸成功的话，0.5 秒内不再全树扫描（autolayout 复位时会自动重跑）
    double now = [NSDate timeIntervalSinceReferenceDate];
    if (gTTVExtendOK == 1 && now - gTTVExtendLast < 0.5) return;
    gTTVExtendLast = now;

    // 找「就是底栏上方那块页面内容」的滚动视图：宽度接近全屏、底边贴着底栏上沿
    UIScrollView *target = nil;
    CGFloat best = -1;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
    NSInteger seen = 0;
    while (stack.count && seen < 6000) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        seen++;
        if (v != bar && ![v isDescendantOfView:bar] && [v isKindOfClass:[UIScrollView class]]) {
            CGRect fw = [v convertRect:v.bounds toView:win];
            CGFloat gap = barWin.origin.y - CGRectGetMaxY(fw);   // >0：内容停在底栏上方
            if (fw.size.width >= winW * 0.80 && fw.size.height > 80 && fabs(gap) < 80) {
                CGFloat score = fw.size.height + (80 - fabs(gap)) * 1000;   // 越贴近底栏分越高
                if (score > best) { best = score; target = (UIScrollView *)v; }
            }
        }
        [stack addObjectsFromArray:v.subviews];
    }
    if (!target) {
        static NSInteger missLog = 0;
        if (missLog++ < 3)
            TLog(ChGlass, @"内容延伸：没找到页面滚动视图（页面结构可能不是 UIScrollView，玻璃下方没有内容可折射）");
        gTTVExtendOK = 0;
        gTTVBackdrop = 0;
        return;
    }

    // 底栏必须在内容之上，否则内容延伸后会盖住图标
    BOOL canUnclip = NO;
    UIView *common = nil;
    for (UIView *a = bar; a && !common; a = a.superview) {
        for (UIView *b = target; b; b = b.superview) if (b == a) { common = a; break; }
    }
    if (common) {
        UIView *barBranch = bar, *tgtBranch = target;
        while (barBranch.superview && barBranch.superview != common) barBranch = barBranch.superview;
        while (tgtBranch.superview && tgtBranch.superview != common) tgtBranch = tgtBranch.superview;
        if (barBranch.superview == common && tgtBranch.superview == common) {
            NSInteger bi = (NSInteger)[common.subviews indexOfObject:barBranch];
            NSInteger ti = (NSInteger)[common.subviews indexOfObject:tgtBranch];
            if (bi != NSNotFound && ti != NSNotFound) {
                if (bi > ti) {
                    canUnclip = YES;                      // 底栏本来就在内容之上，安全
                } else if (bi != ti) {
                    if (!objc_getAssociatedObject(common, &kTTVZOrderKey))
                        objc_setAssociatedObject(common, &kTTVZOrderKey,
                            @{@"v": barBranch, @"i": @(bi)}, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    [common bringSubviewToFront:barBranch];
                    canUnclip = YES;
                    TLog(ChGlass, @"层级：底栏原本在内容之下（%ld < %ld），已提到最上层", (long)bi, (long)ti);
                }
            }
        }
    }
    if (!canUnclip)
        TLog(ChGlass, @"内容延伸：底栏与内容无法确定层级 → 不解除裁切（避免内容盖住图标）");

    CGRect fw = [target convertRect:target.bounds toView:win];
    CGFloat delta = winH - CGRectGetMaxY(fw);

    NSDictionary *bak = objc_getAssociatedObject(target, &kTTVScrollBakKey);
    NSMutableArray *clipBak = bak ? [((NSArray *)bak[@"clips"]) mutableCopy] : [NSMutableArray array];

    // 关键：解除祖先裁切。只改 ScrollView 的 frame 而不放开祖先的 clipsToBounds，
    // 内容仍然被裁在底栏上沿 —— 这正是 v31 白干的原因（玻璃后面还是纯白）。
    NSInteger unclipped = 0;
    if (canUnclip) {
        for (UIView *p = target.superview; p && p != win; p = p.superview) {
            if (p == bar || [p isDescendantOfView:bar]) continue;
            if (!p.clipsToBounds) continue;
            BOOL already = NO;
            for (NSDictionary *d in clipBak) if (d[@"v"] == p) already = YES;
            if (already) continue;
            [clipBak addObject:@{@"v": p, @"c": @(p.clipsToBounds)}];
            p.clipsToBounds = NO;
            unclipped++;
        }
        if (unclipped) gTTVUnclipN += unclipped;
    }

    if (!bak) {
        bak = @{@"h": @(target.frame.size.height),
                @"inset": [NSValue valueWithUIEdgeInsets:target.contentInset],
                @"clips": clipBak};
        objc_setAssociatedObject(target, &kTTVScrollBakKey, bak, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (unclipped) {
        NSMutableDictionary *nb = [bak mutableCopy];
        nb[@"clips"] = clipBak;
        objc_setAssociatedObject(target, &kTTVScrollBakKey, nb, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        bak = nb;
    }

    if (delta >= 2 && canUnclip) {
        CGRect f = target.frame;
        f.size.height = [bak[@"h"] doubleValue] + delta;
        target.frame = f;
        UIEdgeInsets oi = [bak[@"inset"] UIEdgeInsetsValue];
        UIEdgeInsets ni = oi;
        ni.bottom += delta;
        target.contentInset = ni;
        target.scrollIndicatorInsets = ni;
        gTTVBackdrop = 1;
        if (gTTVExtendOK != 1) {
            gTTVExtendOK = 1;
            TLog(ChGlass, @"内容延伸：%@ 补 %.1fpt · 高 %.1f→%.1f · inset底 %.1f→%.1f · 解除裁切 %ld 层（玻璃下方有内容可折射了）",
                 NSStringFromClass([target class]), delta,
                 [bak[@"h"] doubleValue], f.size.height, oi.bottom, ni.bottom, (long)unclipped);
        }
    } else if (delta < 2) {
        gTTVBackdrop = 1;   // 内容本来就在底栏之下
        if (gTTVExtendOK != 1) {
            gTTVExtendOK = 1;
            TLog(ChGlass, @"内容延伸：%@ 已在底栏之下（无需补高）· 解除裁切 %ld 层",
                 NSStringFromClass([target class]), (long)unclipped);
        }
    } else {
        gTTVBackdrop = 0;   // 没把握把内容放到玻璃底下，不硬来
    }
}

// 保证 bar 上有且仅有一个玻璃岛，且永远压在图标之下。返回是否做了改动。
static BOOL TTVEnsureTabGlassOnBar(UIView *bar) {
    if (!bar) return NO;
    NSString *bn = NSStringFromClass([bar class]);
    if (!FeatOn(FeatTabGlass)) {
        UIView *old = objc_getAssociatedObject(bar, &kTTVTabGlassMark);
        if (old) {
            [old removeFromSuperview];
            objc_setAssociatedObject(bar, &kTTVTabGlassMark, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            TLog(ChGlass, @"开关关闭：移除 %@ 上的玻璃岛", bn);
        }
        TTVHideSystemBarBackground(bar, NO);
        TTVRestoreExtendedContent();
        return NO;
    }
    TTVHideSystemBarBackground(bar, YES);

    // v30 修复（305 条日志刷屏的根因）：有效性判断必须认「容器 + 标记 + 挂在 bar 上」，
    // 不能再要求玻璃自己就是 UIVisualEffectView，否则每轮布局都重建一次。
    UIView *box = objc_getAssociatedObject(bar, &kTTVTabGlassMark);
    BOOL ok = box && box.tag == kTTVTabGlassTag && box.superview == bar;
    if (!ok) {
        if (box) [box removeFromSuperview];
        CGRect rf = TTVGlassFloatRect(bar);
        box = [[UIView alloc] initWithFrame:rf];
        box.backgroundColor = [UIColor clearColor];
        box.userInteractionEnabled = NO;
        box.tag = kTTVTabGlassTag;
        box.layer.cornerCurve = kCACornerCurveContinuous;
        box.layer.masksToBounds = NO;                    // 阴影要画到岛外
        box.layer.shadowColor = [UIColor blackColor].CGColor;
        box.layer.shadowOpacity = 0.18;
        box.layer.shadowRadius = 16;
        box.layer.shadowOffset = CGSizeMake(0, 5);
        TTVSetIslandRadius(box, rf.size.height / 2.0);

        // ① 玻璃材质层（原生 UIGlassEffect / 磨砂降级），自己裁圆角
        UIVisualEffectView *ev = [[UIVisualEffectView alloc] initWithEffect:TTVTabGlassEffect()];
        ev.frame = box.bounds;
        ev.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        ev.userInteractionEnabled = NO;
        ev.tag = kTTVTabGlassTag + 1;
        ev.layer.cornerCurve = kCACornerCurveContinuous;
        ev.layer.masksToBounds = YES;
        [box addSubview:ev];

        // ② 载体层：白底上用「中性浅灰」让岛看得见，有内容可折射时降到近乎全透（真玻璃）。
        // 不掺任何紫/蓝，只走中性灰 —— 苹果玻璃落在白底上也只是一块偏灰的薄片。
        UIView *tint = [[UIView alloc] initWithFrame:box.bounds];
        tint.userInteractionEnabled = NO;
        tint.tag = kTTVTabGlassTag + 2;
        tint.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        tint.layer.cornerCurve = kCACornerCurveContinuous;
        tint.layer.masksToBounds = YES;
        tint.backgroundColor = [UIColor colorWithWhite:0.94 alpha:0.92];
        [box addSubview:tint];

        // ③ 边缘高光描边：玻璃那圈亮边
        UIView *edge = [[UIView alloc] initWithFrame:box.bounds];
        edge.userInteractionEnabled = NO;
        edge.backgroundColor = [UIColor clearColor];
        edge.tag = kTTVTabGlassTag + 3;
        edge.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        edge.layer.cornerCurve = kCACornerCurveContinuous;
        edge.layer.borderWidth = 1.0;
        edge.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.92].CGColor;
        edge.layer.masksToBounds = YES;
        [box addSubview:edge];

        // ④ 内圈暗线：在白底上给岛一个硬边界，不然亮边和白底糊在一起（这是「有形体」的关键）
        UIView *inner = [[UIView alloc] initWithFrame:CGRectInset(box.bounds, 0.5, 0.5)];
        inner.userInteractionEnabled = NO;
        inner.backgroundColor = [UIColor clearColor];
        inner.tag = kTTVTabGlassTag + 5;
        inner.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        inner.layer.cornerCurve = kCACornerCurveContinuous;
        inner.layer.borderWidth = 0.5;
        inner.layer.borderColor = [UIColor colorWithWhite:0.0 alpha:0.07].CGColor;
        inner.layer.masksToBounds = YES;
        [box addSubview:inner];

        objc_setAssociatedObject(bar, &kTTVTabGlassMark, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSUInteger at = bar.subviews.count > 1 ? 1 : bar.subviews.count;
        [bar insertSubview:box atIndex:at];
        TLog(ChGlass, @"已装玻璃岛：bar=%@ 岛=%@ bar=%@ 位=%lu 圆角=%.1f 材质=%@",
             bn, NSStringFromCGRect(rf), NSStringFromCGRect(bar.bounds), (unsigned long)at,
             rf.size.height / 2.0, gTTVGlassHow);
    } else {
        NSUInteger cur = [bar.subviews indexOfObject:box];
        if (cur != NSNotFound && cur > 1) [bar insertSubview:box atIndex:1];
    }
    // 帧/圆角校正：只有真变了才改（避免 layout 递归 / 日志刷屏）
    CGRect gf = TTVGlassFloatRect(bar);
    if (!CGRectEqualToRect(box.frame, gf)) {
        box.frame = gf;
        TTVSetIslandRadius(box, gf.size.height / 2.0);
        for (UIView *sub in box.subviews) {
            NSInteger t = sub.tag;
            if (t == kTTVTabGlassTag + 5) sub.frame = CGRectInset(box.bounds, 0.5, 0.5);
            else if (t >= kTTVTabGlassTag + 1 && t <= kTTVTabGlassTag + 3) sub.frame = box.bounds;
        }
    }
    if (box.userInteractionEnabled) box.userInteractionEnabled = NO;
    // v31：选中胶囊 + 页面内容延伸到底栏下方
    @try { TTVUpdateSelectionCapsule(bar, box); } @catch (NSException *e) {}
    @try { TTVExtendContentUnderBar(bar); } @catch (NSException *e) {}
    // v32：按「玻璃下方到底有没有内容」决定材质（有 → 近乎全透真玻璃；没有 → 中性浅灰，保证看得见）
    @try { TTVSetIslandMaterial(box, gTTVBackdrop == 1); } @catch (NSException *e) {}
    return YES;
}

// 递归遍历某视图树，对所有「像底栏」的视图应用玻璃。命中数累加到 *hit。
static void TTVApplyGlassInViewTree(UIView *v, NSInteger *hit) {
    if (!v) return;
    if (TTVIsTabBarLike(v)) {
        if (hit) (*hit)++;
        TTVEnsureTabGlassOnBar(v);
    }
    for (UIView *s in v.subviews) TTVApplyGlassInViewTree(s, hit);
}

// 最近一次扫描结果（诊断用）。初值 -1 保证第一次扫描一定写日志。
static NSInteger gTTVGlassBarHits = -1;
static NSInteger gTTVGlassWinCount = 0;

// 开关切换 / 安装后 / ticker 周期调用：扫描所有可见 window 应用玻璃。
static NSInteger gStrayScanPass = 0;
static void TTVApplyTabGlassNow(void) {
    NSInteger bars = 0, wins = 0;
    BOOL doStray = (gStrayScanPass < 3);      // v30：只在启动最初几轮清残留，避免每 1.2 秒全树遍历
    gStrayScanPass++;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (!w || w.hidden) continue;
        wins++;
        if (doStray) TTVClearStrayGlassInTree(w);  // 清 v28 误插残留
        TTVApplyGlassInViewTree(w, &bars);
    }
    // 只在命中数变化时打日志（初值 -1 → 首次必打）；命中 0 = 没找到底栏 = 「没生效」典型症状
    if (bars != gTTVGlassBarHits) {
        TLog(ChGlass, @"扫描：可见windows=%ld · 命中底栏=%ld · 已装hook=%lu",
             (long)wins, (long)bars, (unsigned long)gFeatHook[FeatTabGlass]);
    }
    gTTVGlassBarHits = bars;
    gTTVGlassWinCount = wins;
}

// hook 落点：① TT 自定义 TabBar _TtC13HomeComponent8TTTabbar / TTTabbar 的 -layoutSubviews；
// ② 兜底 hook 系统 UITabBar 的 -layoutSubviews（TT 底栏若继承 UITabBar 且没有自有实现时覆盖）。
// 保留原始 IMP，call orig 后再确保玻璃层，避免 v23 那种自递归。
static void TTVHookTabBarLayout(Class cls, NSString *label) {
    SEL sel = sel_registerName("layoutSubviews");
    Method m = NULL;
    if (!cls) { TLog(ChGlass, @"hook %@：类为空，跳过", label); return; }
    if (!OwnMethod(cls, sel, &m)) {
        TLog(ChGlass, @"hook %@：%@ 无自有 layoutSubviews（继承实现，靠 UITabBar 兜底）", label, NSStringFromClass(cls));
        return;
    }
    NSString *tag = [NSString stringWithFormat:@"TabGlass-%@-layoutSubviews", label];
    if (MethodTaken(m, tag)) {
        TLog(ChGlass, @"hook %@：%@ 的 layoutSubviews 已被占用，跳过", label, NSStringFromClass(cls));
        return;
    }
    IMP orig = method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^(id self) {
        @try { ((void (*)(id, SEL))orig)(self, sel); } @catch (NSException *e) {}
        if (FeatOn(FeatTabGlass)) {
            @try { TTVEnsureTabGlassOnBar((UIView *)self); } @catch (NSException *e) {}
        }
    }));
    gHookOK++;
    gFeatHook[FeatTabGlass]++;
    TLog(ChGlass, @"hook 成功：%@ (%@) 的 layoutSubviews 已接管", label, NSStringFromClass(cls));
}

static void InstallTabGlassHooks(void) {
    TLog(ChGlass, @"===== 安装 Tab 栏玻璃 hook 开始（开关=%@）=====", FeatOn(FeatTabGlass) ? @"开" : @"关");
    Class custom = NSClassFromString(@"_TtC13HomeComponent8TTTabbar");
    if (!custom) custom = NSClassFromString(@"TTTabbar");
    if (custom) {
        TLog(ChGlass, @"找到自定义底栏类：%@", NSStringFromClass(custom));
        TTVHookTabBarLayout(custom, @"TTTabbar");
    } else {
        TLog(ChGlass, @"未找到自定义底栏类(_TtC13HomeComponent8TTTabbar / TTTabbar)，仅用 UITabBar 兜底");
    }
    // 兜底：系统 UITabBar 一定有自有 layoutSubviews，保证至少有一个触发点
    TTVHookTabBarLayout([UITabBar class], @"UITabBar-兜底");
    TLog(ChGlass, @"===== 安装完成：TabGlass hook 数=%lu =====", (unsigned long)gFeatHook[FeatTabGlass]);
    // 安装后延迟应用一次（此时 TabBar 可能还没布局出来）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try { TTVApplyTabGlassNow(); } @catch (NSException *e) { TLog(ChGlass, @"延迟应用异常：%@", e.reason); }
    });
}

// v28：手动诊断。面板「维护 → Tab玻璃诊断」调用，一次写全当前状态，方便直接按日志定位。
static void TTVGlassDiag(void) {
    TLog(ChGlass, @"========== Tab玻璃诊断 开始 ==========");
    id raw = [[NSUserDefaults standardUserDefaults] objectForKey:@"ttvc_f_tab_glass"];
    TLog(ChGlass, @"开关：内存=%@ · 保存值=%@ · iOS=%@ · 原生UIGlassEffect=%@",
         FeatOn(FeatTabGlass) ? @"开" : @"关",
         raw ? [raw description] : @"(未写,用默认YES)",
         TTVIOSVer(), TTVHasNativeGlass() ? @"有" : @"无→只会是磨砂降级");
    TLog(ChGlass, @"hook：TabGlass装=%lu · 全部成功=%lu · 全部跳过=%lu · 上次扫描(底栏%ld/window%ld)",
         (unsigned long)gFeatHook[FeatTabGlass], (unsigned long)gHookOK, (unsigned long)gHookMiss,
         (long)gTTVGlassBarHits, (long)gTTVGlassWinCount);

    // v30：把 UIGlassEffect 真实暴露的方法/属性写进日志，下次升级不用再猜初始化器
    Class G = NSClassFromString(@"UIGlassEffect");
    if (G) {
        unsigned int n = 0;
        Method *ms = class_copyMethodList(G, &n);
        NSMutableString *sm = [NSMutableString string];
        for (unsigned i = 0; i < n && i < 16; i++) [sm appendFormat:@"%s ", sel_getName(method_getName(ms[i]))];
        if (ms) free(ms);
        unsigned int cn2 = 0;
        Method *cm = class_copyMethodList(object_getClass(G), &cn2);
        NSMutableString *sc = [NSMutableString string];
        for (unsigned i = 0; i < cn2 && i < 10; i++) [sc appendFormat:@"%s ", sel_getName(method_getName(cm[i]))];
        if (cm) free(cm);
        TLog(ChGlass, @"UIGlassEffect 实例方法(%u)：%@", n, sm);
        TLog(ChGlass, @"UIGlassEffect 类方法(%u)：%@", cn2, sc);
        TLog(ChGlass, @"UIGlassEffect 能力：style=%@ · setInteractive:=%@ · effectWithStyle:=%@",
             class_getInstanceMethod(G, sel_registerName("style")) ? @"有" : @"无",
             class_getInstanceMethod(G, sel_registerName("setInteractive:")) ? @"有" : @"无",
             class_getClassMethod(G, sel_registerName("effectWithStyle:")) ? @"有" : @"无");
    }

    NSUInteger winIdx = 0, barIdx = 0, totalNodes = 0;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        winIdx++;
        TLog(ChGlass, @"window#%lu 类=%@ hidden=%@ frame=%@",
             (unsigned long)winIdx, NSStringFromClass([w class]),
             w.hidden ? @"YES" : @"NO", NSStringFromCGRect(w.frame));
        // 迭代式遍历（不用递归 block），找「像底栏」的视图
        NSMutableArray *stack = [NSMutableArray arrayWithArray:w.subviews];
        while (stack.count && totalNodes < 5000) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            totalNodes++;
            if (TTVIsTabBarLike(v)) {
                barIdx++;
                UIView *glass = objc_getAssociatedObject(v, &kTTVTabGlassMark);
                NSString *glassState;
                if (!glass) glassState = @"无";
                else if (!glass.superview) glassState = @"有但未挂载";
                else {
                    NSUInteger gi = [v.subviews indexOfObject:glass];
                    glassState = [NSString stringWithFormat:@"已挂载 位=%lu/%lu frame=%@",
                                  (unsigned long)gi, (unsigned long)v.subviews.count,
                                  NSStringFromCGRect(glass.frame)];
                }
                TLog(ChGlass, @"  底栏#%lu 类=%@ frame=%@ 是UITabBar=%@ subviews=%lu 玻璃=%@",
                     (unsigned long)barIdx, NSStringFromClass([v class]), NSStringFromCGRect(v.frame),
                     [v isKindOfClass:[UITabBar class]] ? @"是" : @"否-自定义",
                     (unsigned long)v.subviews.count, glassState);
                // v30：岛体三件套（材质 / 渐变 / 高光边）是否齐全 + 系统底色是否让开
                BOOL hasEv = NO, hasTint = NO, hasEdge = NO, hasCap = NO, hasInner = NO;
                CGFloat tintA = -1;
                for (UIView *sb in glass.subviews) {
                    if (sb.tag == kTTVTabGlassTag + 1) hasEv = YES;
                    if (sb.tag == kTTVTabGlassTag + 2) { hasTint = YES; tintA = CGColorGetAlpha(sb.backgroundColor.CGColor); }
                    if (sb.tag == kTTVTabGlassTag + 3) hasEdge = YES;
                    if (sb.tag == kTTVTabGlassTag + 4) hasCap = !sb.hidden;
                    if (sb.tag == kTTVTabGlassTag + 5) hasInner = YES;
                }
                NSDictionary *bak = objc_getAssociatedObject(v, &kTTVBarBakKey);
                TLog(ChGlass, @"    岛体：材质层=%@ 载体=%@(a=%.2f) 高光边=%@ 内圈暗线=%@ 选中胶囊=%@ 圆角=%.1f 材质来源=%@",
                     hasEv ? @"有" : @"缺", hasTint ? @"有" : @"缺", tintA,
                     hasEdge ? @"有" : @"缺", hasInner ? @"有" : @"缺",
                     hasCap ? @"有" : @"无", glass.layer.cornerRadius, gTTVGlassHow);
                TLog(ChGlass, @"    系统底色：bar自体%@ · 已隐藏背景层=%lu（关开关原样还原）",
                     (v.backgroundColor && CGColorGetAlpha(v.backgroundColor.CGColor) > 0.01) ? @"未置透明" : @"已透明",
                     (unsigned long)[(NSArray *)bak[@"hidden"] count]);
                // v30：逐个列出底栏子视图（类名/tag/是否隐藏/底色），白底到底是谁画的，一眼可查
                NSMutableString *kids = [NSMutableString string];
                NSUInteger ki = 0;
                for (UIView *sb in v.subviews) {
                    if (ki >= 6) { [kids appendString:@" …"]; break; }
                    UIColor *bc = sb.backgroundColor;
                    [kids appendFormat:@"[%lu]%@ tag=%ld %@ bgA=%.2f ",
                     (unsigned long)ki, NSStringFromClass([sb class]), (long)sb.tag,
                     sb.hidden ? @"隐藏" : @"显示",
                     bc ? CGColorGetAlpha(bc.CGColor) : 0.0];
                    ki++;
                }
                if (kids.length) TLog(ChGlass, @"    子视图：%@", kids);
            }
            [stack addObjectsFromArray:v.subviews];
        }
    }
    TLog(ChGlass, @"遍历：window=%lu · 底栏=%lu · 节点=%lu",
         (unsigned long)winIdx, (unsigned long)barIdx, (unsigned long)totalNodes);
    if (barIdx == 0) TLog(ChGlass, @"[注意] 没找到任何底栏视图 → 这就是没生效的原因：类名不匹配或底栏还没加载");
    else if (!gFeatHook[FeatTabGlass]) TLog(ChGlass, @"[注意] 找到底栏但 hook=0 → layoutSubviews 没接管，只能靠周期扫描");
    else TLog(ChGlass, @"结论：底栏存在且 hook 已装；若仍看不到玻璃，检查上面玻璃层状态/位置/效果类型");
    TLog(ChGlass, @"内容可折射（决定是不是真液态）：%@ · 延伸=%@ · 已解除祖先裁切 %ld 层",
         gTTVBackdrop ? @"有 → 玻璃下方有内容" : @"没有 → 玻璃后面是白底，只能是浅灰玻璃块",
         gTTVExtendOK ? @"成功" : @"失败",
         (long)gTTVUnclipN);
    TLog(ChGlass, @"版本=v32 · 已清理v28误插=%ld · 圆角=高度/2 · 无彩色渐变 · 材质=%@",
         (long)gStrayCleaned, gTTVGlassHow);
    TLog(ChGlass, @"自检三问：①材质层/载体/高光边/内圈暗线/选中胶囊是否齐 ②材质是否『磨砂降级』 ③内容延伸是否『已延伸』");
    TLog(ChGlass, @"========== Tab玻璃诊断 结束 ==========");
}

static void InstallAllHooks(void) {
    if (gInstallRunning) return;
    gInstallRunning = YES;
    @autoreleasepool {
        TLog(ChScan, @"===== 开始安装 hooks (v18) =====");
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
        @try { InstallTabGlassHooks(); } @catch (NSException *e) { TLog(ChScan, @"Tab栏玻璃 hook 异常 %@", e.reason); }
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
    [s appendFormat:@"TT 增强 v%ld · 多功能版\n", (long)kBuildNo];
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
        // v29：玻璃通道取全部缓冲（诊断行），其余仍取 12 条即可
        [s appendString:ChReport(ch, ch == ChGlass ? ChCap(ch) : 12)];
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


// ===== v18 本地模块：给面板页用的前向声明（真实现在文件末尾）=====
// 面板类在文件前半部分，看不到末尾那些 static 变量，只能通过函数访问。
// v20：头像旁官方标识开关（真实定义在文件末尾的主页模块，这里先声明，同一变量）
static BOOL gAvatarBadgeOn;

static NSString *FmtNum(NSInteger v);
static NSString *FmtShort(NSInteger v);

static NSInteger WalletCoins(void);
static NSInteger WalletDiamond(void);
static void      WalletSetCoins(NSInteger v);
static void      WalletSetDiamond(NSInteger v);
static void      WalletTopUp(void);
static void      WalletClearAll(void);

static NSString *WalletGiftName(void);
static NSString *WalletGiftNameOf(int idx);
static NSInteger WalletGiftPriceOf(int idx);
static UIImage  *WalletGiftIcon(NSInteger idx);
static NSInteger WalletGiftPrice(void);
static NSInteger WalletRankPrice(NSInteger lv);
static int       WalletGiftCount(void);
static NSString *WalletGiftTitle(int idx);
static BOOL      WalletSendGift(int idx, NSInteger count);

static NSString *WalletRankLine(void);
static NSString *WalletMysteryLine(void);
static BOOL      WalletBuyRank(NSInteger lv);
static BOOL      WalletBuyMystery(NSInteger days, NSInteger cost);
static void      WalletMysteryOff(void);
static void      WalletResetNobleValue(void);
static void      WalletResetNobleDays(NSInteger d);

static NSString *WalletGuestStat(void);
static BOOL      WalletStartGuests(NSInteger n);
static void      WalletStopGuests(void);
static BOOL      IsInVoiceRoom(void);   // v22：进房页与 GuestStart 都要用，先声明
static void      TTVAvatarLoad(NSString *u, UIImageView *iv);   // 定义在「成员条头像」段
static NSString *GuestLastError(void);

static void      WalletClearGuests(void);
static void      WalletClearCache(void);
static NSInteger WalletGuestCacheCount(void);


// 送礼页的当前选择（面板与末尾实现共用）
static NSInteger gWalletGiftIdx = 0;
static NSInteger gWalletGiftCount = 1;

#pragma mark - 面板

#pragma mark - 面板（独立窗口，不再用 present，避免盖在房间窗口下面）

static void HidePanel(void);

// 进房模块的真实定义在文件末尾，这里只声明，面板才看得到
static NSArray<NSDictionary *> *GuestCacheAll(void);
static NSArray<NSDictionary *> *GuestArrivedAll(void);
static NSInteger GuestStaySeconds(void);
static void      GuestSetStay(NSInteger sec);
static BOOL      GuestFeedOn(void);
static void      GuestSetFeed(BOOL on);
static void      GuestKickGuest(uint64_t uid);
static NSInteger GuestTargetCount(void);
static void      GuestSetTarget(NSInteger n);
static BOOL      GuestStart(NSInteger n);
static void      GuestStop(void);
static void      GuestResetPool(void);
static void      GuestKickAll(void);

@interface TTSPanelVC : UIViewController <UIGestureRecognizerDelegate>
@property (nonatomic, copy)   void (^sheetSave)(NSString *text, NSInteger idx);
@property (nonatomic, assign) NSInteger sheetSel;
- (UIView *)buildWalletPage;
- (void)refreshWalletRows;
- (UIView *)buildRoomPage;
- (void)refreshRoomRows;
@end

@implementation TTSPanelVC {
    UISegmentedControl *_seg;
    UIView *_pageFunc;
    UIView *_pageFake;
    UIView *_pageLook;
    UIView *_pageWallet;
    UIView *_pageRoom;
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

    UILabel *title = RowLabel([NSString stringWithFormat:@"TT 增强 v%ld", (long)kBuildNo],
                              17, UIFontWeightSemibold, [UIColor labelColor]);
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

    _seg = [[UISegmentedControl alloc] initWithItems:@[@"功能", @"伪装", @"外观", @"钱包", @"进房", @"日志"]];
    _seg.selectedSegmentIndex = 0;
    [_seg addTarget:self action:@selector(onSeg:) forControlEvents:UIControlEventValueChanged];
    _seg.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_seg];

    // v19：五个页面各自兜异常。以前任何一页构建时抛异常都会直接把整个 App 带走，
    // 表现就是「长按后面板一出来就崩」。现在单页失败只少一页，面板照样能用。
    @try { _pageFunc = [self buildFuncPage]; }
    @catch (NSException *e) { TLog(ChCrash, @"功能页构建失败：%@", e.reason); _pageFunc = [UIView new]; }
    @try { _pageFake = [self buildFakePage]; }
    @catch (NSException *e) { TLog(ChCrash, @"伪装页构建失败：%@", e.reason); _pageFake = [UIView new]; }
    @try { _pageLook = [self buildLookPage]; }
    @catch (NSException *e) { TLog(ChCrash, @"外观页构建失败：%@", e.reason); _pageLook = [UIView new]; }
    @try { _pageWallet = [self buildWalletPage]; }
    @catch (NSException *e) { TLog(ChCrash, @"钱包页构建失败：%@", e.reason); _pageWallet = [UIView new]; }
    @try { _pageRoom = [self buildRoomPage]; }
    @catch (NSException *e) { TLog(ChCrash, @"进房页构建失败：%@", e.reason); _pageRoom = [UIView new]; }
    @try { _pageLog  = [self buildLogPage]; }
    @catch (NSException *e) { TLog(ChCrash, @"日志页构建失败：%@", e.reason); _pageLog = [UIView new]; }
    [self.view addSubview:_pageFunc];
    [self.view addSubview:_pageFake];
    [self.view addSubview:_pageLook];
    [self.view addSubview:_pageWallet];
    [self.view addSubview:_pageRoom];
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
    for (UIView *p in @[_pageFunc, _pageFake, _pageLook, _pageWallet, _pageRoom, _pageLog]) {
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
    _pageWallet.hidden = YES;
    _pageRoom.hidden = YES;
    _pageLog.hidden = YES;

    @try { [self refreshFakeRows]; } @catch (NSException *e) { TLog(ChCrash, @"伪装页刷新失败：%@", e.reason); }
    @try { [self refreshLookRows]; } @catch (NSException *e) { TLog(ChCrash, @"外观页刷新失败：%@", e.reason); }
    @try { [self refreshWalletRows]; } @catch (NSException *e) { TLog(ChCrash, @"钱包页刷新失败：%@", e.reason); }
    @try { [self refreshRoomRows]; } @catch (NSException *e) { TLog(ChCrash, @"进房页刷新失败：%@", e.reason); }
    dispatch_async(dispatch_get_main_queue(), ^{
        @try { [self onRefresh]; } @catch (NSException *e) { TLog(ChCrash, @"日志页刷新失败：%@", e.reason); }
    });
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
        self.view.transform = CGAffineTransformIdentity;   // 不做回弹动画，直接归位
        if (dy > 110) HidePanel();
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
    [self refreshWalletRows];
    [self closeSheet];
    TLog(ChCore, @"功能配置已恢复默认");
}

- (void)onResetFake {
    ResetFakeConfig();
    [self refreshFakeRows];
    [self refreshLookRows];
    [self refreshWalletRows];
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
        [self swRow:FeatAutoReport],
        [self swRow:FeatBarrage],
        ButtonRow(@"弹幕字号：默认 / 22 / 26 / 30", self, @selector(onBarrageFont)),
        ButtonRow(@"弹幕颜色：默认 / 白 / 黄 / 青 / 粉", self, @selector(onBarrageColor)),
    ]);
    UIView *globalCard = Card(@"全局", @[
        [self swRow:FeatSelfOnly],
        [self swRow:FeatTabGlass],
        [self swRow:FeatBadge],
        [self swRow:FeatDark],
        [self swRow:FeatLight],
        [self swRow:FeatSpoof],
    ]);
    UIView *opsCard = Card(@"维护", @[
        ButtonRow(@"Tab玻璃诊断（写日志）", self, @selector(onGlassDiag)),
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
        @[aboutCard, adCard, msgCard, roomCard, globalCard, opsCard, statCard]];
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
    if (i >= 18 && i <= 21) return (v > 0) ? @"开" : @"关";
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
        [self swRow:FeatSelfOnly],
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

    UILabel *note = RowLabel(@"点右边的数字直接改；填 -1 表示这一项不伪装。等级三项默认 100（最高）。装扮 / 关心 / 背景 / 气泡都是开关，点一下开、再点一下关。所有数据只改本机显示：你自己看到的是伪装值，别人看他自己的页面仍是真实值（帖子除外，帖子数字本地渲染，别人看他的帖子不受影响）。",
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
        dispatch_async(dispatch_get_main_queue(), ^{
            // 面板窗口默认不抢 key（抢了会在关闭后把全局触摸卡死）。
            // 只有要弹键盘时才让它临时变 key，关闭面板时 HidePanel 会把 key 还回去。
            UIWindow *pw = self.view.window;
            if (pw && ![pw isKeyWindow]) [pw makeKeyWindow];
            [tf becomeFirstResponder];
        });
    }
}

- (void)onFakeTap:(UIButton *)b {
    int i = (int)b.tag;
    if (i < 0 || i >= kFakeCount) return;
    NSString *key = FakeKey(i);
    NSString *title = [NSString stringWithUTF8String:kFake[i].title] ?: @"?";

    // 装扮 / 关心 / 背景 / 气泡：一个开关就够，不再让人填 ID
    if (i >= 18 && i <= 21) {
        BOOL on = (FakeInt(key) > 0);
        FakeSetInt(key, on ? 0 : 1);
        TLog(ChDress, @"%@ → %@", title, on ? @"关" : @"开");
        [self refreshFakeRows];
        return;
    }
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
    [self setPick:2007 value:[NSString stringWithFormat:@"%ld 级", (long)LookMemberLv()]];
    [self setPick:2001 value:(gLookNoble > 0 ? LookNobleTitle(gLookNoble) : @"关闭")];
    [self setPick:2002 value:[NSString stringWithFormat:@"%ld", (long)gLookNobleValue]];
    [self setPick:2003 value:[NSString stringWithFormat:@"%ld 天", (long)gLookNobleDays]];
    [self setPick:2004 value:gLookNobleBottom];
    [self setPick:2005 value:(gLookMystery ? @"已开启" : @"关闭")];
    [self setPick:2006 value:[NSString stringWithFormat:@"%ld", (long)gLookMysteryLevel]];
}

- (void)onLookSwitch:(UISwitch *)sw {
    if (sw.tag == 3002) {
        LookSetInt(@"ttvc_look_avbadge", sw.on ? 1 : 0);
        gAvatarBadgeOn = sw.on;
        TLog(ChLook, @"头像旁标识 %@", sw.on ? @"开" : @"关");
        return;
    }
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
    if (tag == 2007) {
        NSMutableArray *opts = [NSMutableArray array];
        for (NSInteger i = 1; i <= 8; i++) [opts addObject:[NSString stringWithFormat:@"%ld 级", (long)i]];
        [self sheetWithTitle:@"会员标识等级"
                         sub:@"对应包内 ic_profile_superplayer_lv1-8 官方图标"
                     text:nil numeric:NO choices:opts selected:(LookMemberLv() - 1)
                      onSave:^(NSString *t, NSInteger idx) {
            LookSetInt(@"ttvc_look_member_level", idx + 1);
            LookLoad();
            ApplyLookVisible();
            TLog(ChLook, @"会员等级 → %ld 级", (long)(idx + 1));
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
        [self pickRow:2007 title:@"会员等级" sub:@"1-8 级，对应包内 ic_profile_superplayer_lv1-8"],
        SwitchRow(@"头像旁显示标识", @"我的页头像右下角用官方图显示会员 / 贵族标识",
                  gAvatarBadgeOn, 3002, self, @selector(onLookSwitch:)),
    ]);

    UIView *nobleCard = Card(@"贵族特权（主页生效）", @[
        [self pickRow:2001 title:@"贵族称号" sub:@"少爵 / 男爵 … 国王，主页贵族入口显示已开通"],
        [self pickRow:2002 title:@"当前贵族值" sub:@"贵族界面底部数字"],
        [self pickRow:2003 title:@"剩余天数" sub:@"贵族界面剩余时间"],
        [self pickRow:2004 title:@"底部文案" sub:@"「暂未成为贵族」会替换成这句"],
    ]);

    UIView *mysCard = Card(@"神秘人特权（本地）", @[
        [self pickRow:2005 title:@"神秘人身份" sub:@"开通状态本地显示"],
        [self pickRow:2006 title:@"神秘人等级" sub:@"身份卡上的等级数字"],
    ]);

    UILabel *note = RowLabel(@"图标全部是 TT 安装包里的真图：会员标识 ic_profile_superplayer_lv1-8、姓名条 img_room_vip_lv1-8、贵族 noble_1-9 / big_noble_1-9、神秘人 ic_mysterymen_medal。自绘的徽章浮层和贵族卡浮层已经整块删掉，不会再出现。注：ic_profile_svip_lv* 是 TT 的下载资源（包内没有这张图），所以 SVIP / 年费 SVIP 用同等级的超级玩家真图顶上，不会空白、也不会拿普通 VIP 图冒充。",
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
    // v29：日志页顶部「复制本页」按钮 —— 一键把当前通道全部日志写入剪贴板
    UIButton *copyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [copyBtn setTitle:@"复制本页日志" forState:UIControlStateNormal];
    copyBtn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    [copyBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    copyBtn.backgroundColor = BrandBlue();
    copyBtn.layer.cornerRadius = 12;
    copyBtn.layer.cornerCurve = kCACornerCurveContinuous;
    copyBtn.contentEdgeInsets = UIEdgeInsetsMake(4, 12, 4, 12);
    copyBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [copyBtn addTarget:self action:@selector(onCopyChannel) forControlEvents:UIControlEventTouchUpInside];
    [v addSubview:copyBtn];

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
        [copyBtn.topAnchor constraintEqualToAnchor:v.topAnchor constant:2],
        [copyBtn.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-16],
        [copyBtn.heightAnchor constraintEqualToConstant:28],

        [_chipBar.topAnchor constraintEqualToAnchor:copyBtn.bottomAnchor constant:6],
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
    _seg.selectedSegmentIndex = 4;
    _pageFunc.hidden = YES;
    _pageFake.hidden = YES;
    _pageLook.hidden = YES;
    _pageWallet.hidden = YES;
    _pageLog.hidden = NO;
    [self updateChips];
    [self refreshLogText];
}

- (void)onSeg:(UISegmentedControl *)s {
    NSInteger i = s.selectedSegmentIndex;
    _pageFunc.hidden = (i != 0);
    _pageFake.hidden = (i != 1);
    _pageLook.hidden = (i != 2);
    _pageWallet.hidden = (i != 3);
    _pageRoom.hidden = (i != 4);
    _pageLog.hidden  = (i != 5);
    if (i == 1) [self refreshFakeRows];
    if (i == 2) [self refreshLookRows];
    if (i == 3) [self refreshWalletRows];
    if (i == 4) [self refreshRoomRows];
    if (i == 5) [self refreshLogText];
}

- (void)onChip:(UIButton *)b {
    _filter = (TTLogCh)b.tag;
    [self updateChips];
    [self refreshLogText];
}

// v29：一键复制当前通道全部日志（含时间戳），绕开 UITextView 长按选择失败的问题
- (void)onCopyChannel {
    NSArray *lines = (_filter == ChCrash) ? @[] : ChLogs(_filter);
    NSMutableString *txt = [NSMutableString stringWithFormat:@"【%@ · v%ld】累计 %lu 条\n",
                            ChName(_filter), (long)kBuildNo, (unsigned long)gHit[_filter]];
    if (_filter == ChCrash) {
        [txt appendString:CrashSection()];
    } else if (!lines.count) {
        [txt appendString:@"  (还没有日志)\n"];
    } else {
        for (NSString *ln in lines) [txt appendFormat:@"  %@\n", ln];
    }
    [UIPasteboard generalPasteboard].string = txt;
    TLog(ChCore, @"已复制「%@」通道 %lu 条日志", ChName(_filter), (unsigned long)lines.count);
    // 复制到剪贴板后用按钮短暂反馈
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
    __weak typeof(self) ws = self;
    [self sheetWithTitle:@"欢迎语模板"
                     sub:@"{name} 会替换成进房用户昵称，最多 60 字"
                    text:cur
                 numeric:NO
                 choices:nil
                selected:0
                  onSave:^(NSString *t, NSInteger idx) {
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        [d setObject:(t ?: @"") forKey:@"ttvc_welcome_text"];
        [d synchronize];
        TLog(ChWelcome, @"模板 → %@", t.length ? t : @"(空)");
        [ws onRefresh];
    }];
}

- (void)onEditKeywords {
    NSArray *cur = gKeywords ?: @[];
    __weak typeof(self) ws = self;
    [self sheetWithTitle:@"屏蔽关键词"
                     sub:@"用逗号分隔，含这些词的文本在本地显示为空"
                    text:[cur componentsJoinedByString:@","]
                 numeric:NO
                 choices:nil
                selected:0
                  onSave:^(NSString *t, NSInteger idx) {
        NSArray *raw = [(t ?: @"") componentsSeparatedByCharactersInSet:
                        [NSCharacterSet characterSetWithCharactersInString:@",，;；\n "]];
        NSMutableArray *m = [NSMutableArray array];
        for (NSString *x0 in raw) {
            NSString *x = [x0 stringByTrimmingCharactersInSet:
                           [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (x.length) [m addObject:x];
        }
        SaveKeywords(m);
        TLog(ChKeyword, @"词表更新为 %lu 个：%@", (unsigned long)m.count,
             [m componentsJoinedByString:@" / "]);
        [ws onRefresh];
    }];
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
    __weak typeof(self) ws = self;
    [self sheetWithTitle:@"探测类名"
                     sub:@"输入关键词，例如 Profile / Personal / Praise / Mic。结果写进「日志 → 安装」"
                    text:@""
                 numeric:NO
                 choices:nil
                selected:0
                  onSave:^(NSString *t, NSInteger idx) {
        NSString *kw = [(t ?: @"") stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!kw.length) return;
        TLog(ChScan, @"开始探测「%@」…", kw);
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            (void)ProbeClasses(kw);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!ws) return;
                [ws showLog:ChScan];
            });
        });
    }];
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

- (void)onGlassDiag {
    ChClear(ChGlass);              // 先清掉刷屏的层级校正，诊断行排最前
    TTVGlassDiag();
    // 直接把诊断写进剪贴板——用户不用再手动选中复制
    NSArray *lines = ChLogs(ChGlass);
    NSMutableString *txt = [NSMutableString stringWithFormat:@"【Tab玻璃诊断 · v%ld】\n", (long)kBuildNo];
    for (NSString *ln in lines) [txt appendFormat:@"%@\n", ln];
    [UIPasteboard generalPasteboard].string = txt;
    [self showLog:ChGlass];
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

#pragma mark 钱包页（v18 本地消费）

- (UILabel *)walletHint:(NSString *)t {
    UILabel *l = RowLabel(t, 11.5, UIFontWeightRegular, [UIColor secondaryLabelColor]);
    l.numberOfLines = 0;
    return l;
}

- (UIView *)buildWalletPage {
    UIScrollView *sv = [UIScrollView new];
    sv.alwaysBounceVertical = YES;
    sv.translatesAutoresizingMaskIntoConstraints = NO;

    UIStackView *stack = [UIStackView new];
    stack.tag = 9200;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [sv addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:sv.topAnchor constant:12],
        [stack.leadingAnchor constraintEqualToAnchor:sv.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:sv.trailingAnchor constant:-16],
        [stack.bottomAnchor constraintEqualToAnchor:sv.bottomAnchor constant:-24],
    ]];
    return sv;
}

- (void)refreshWalletRows {
  @try {
    UIScrollView *sv = (UIScrollView *)_pageWallet;
    if (![sv isKindOfClass:[UIScrollView class]]) return;
    UIStackView *stack = (UIStackView *)[sv viewWithTag:9200];
    if (![stack isKindOfClass:[UIStackView class]]) return;

    for (UIView *v in [stack.arrangedSubviews copy]) {
        [stack removeArrangedSubview:v];
        [v removeFromSuperview];
    }

    [stack addArrangedSubview:Card(@"本地钱包 · 不联网", @[
        RowLabel([NSString stringWithFormat:@"伪T豆    %@", FmtNum(WalletCoins())],
                 16, UIFontWeightSemibold, [UIColor labelColor]),
        RowLabel([NSString stringWithFormat:@"红钻      %@", FmtNum(WalletDiamond())],
                 16, UIFontWeightSemibold, [UIColor labelColor]),
        [self walletHint:@"这两个数字只存在这台手机上。T豆不是真钱，加多少都不扣款，送礼也不产生任何真实消费。"],
        ButtonRow(@"修改伪T豆数量…", self, @selector(onWalletEditCoin)),
        ButtonRow(@"修改红钻数量…", self, @selector(onWalletEditDiamond)),
        ButtonRow(@"+10,000 伪T豆 / +1,000 红钻（本地加）", self, @selector(onWalletTopUp)),
        ButtonRow(@"清零本地余额", self, @selector(onWalletClear)),
    ])];

    // v20：8 个礼物全部平铺出来，点哪个送哪个，一次一个，不再先「选择礼物」再「送出」。
    NSMutableArray *giftRows = [NSMutableArray array];
    [giftRows addObject:RowLabel([NSString stringWithFormat:@"连击 ×%ld    送出后扣伪T豆",
                                  (long)gWalletGiftCount],
                                 13, UIFontWeightMedium, [UIColor labelColor])];
    [giftRows addObject:[self walletHint:@"下面每个礼物都能直接点，点一下送一个（按上面的连击数）。特效叠在当前画面上，纯本机渲染，不发网络、不扣真钱。"]];
    int gcount = WalletGiftCount();
    for (int gi = 0; gi < gcount; gi++) {
        [giftRows addObject:[self giftRow:gi]];
    }
    [giftRows addObject:ButtonRow(@"修改连击数量…", self, @selector(onWalletEditCount))];
    [stack addArrangedSubview:Card(@"本地送礼 · 点哪个送哪个", giftRows)];

    [stack addArrangedSubview:Card(@"贵族特权 · 伪T豆购买", @[
        RowLabel(WalletRankLine(), 13, UIFontWeightMedium, [UIColor labelColor]),
        [self walletHint:@"买完只在本机显示：主页头像旁、贵族卡、称号位会跟着变。服务器没有你的贵族记录，别人看不到，专属礼物/折扣也不会真的生效。"],
        ButtonRow(@"购买 / 升级爵位…", self, @selector(onWalletBuyRank)),
        ButtonRow(@"重设贵族值", self, @selector(onWalletResetRankValue)),
        ButtonRow(@"重设剩余天数…", self, @selector(onWalletResetRankDays)),
    ])];

    [stack addArrangedSubview:Card(@"神秘人特权 · 伪T豆购买", @[
        RowLabel(WalletMysteryLine(), 13, UIFontWeightMedium, [UIColor labelColor]),
        [self walletHint:@"开通后主页、个人卡、房间名片上会显示神秘人标识与等级，同样只在本机。"],
        ButtonRow(@"购买 7 天（3,000 T豆）", self, @selector(onWalletMystery7)),
        ButtonRow(@"购买 30 天（10,000 T豆）", self, @selector(onWalletMystery30)),
        ButtonRow(@"关闭神秘人身份", self, @selector(onWalletMysteryOff)),
    ])];

    [stack addArrangedSubview:Card(@"本地进房 · 真实主页缓存", @[
        RowLabel(WalletGuestStat(), 12.5, UIFontWeightRegular, [UIColor secondaryLabelColor]),
        [self walletHint:@"观众全部来自你浏览过的别人主页（自动缓存，自己主页不算）。人数自己填，来的人按缓存随机取，1~2.5 秒一个，直接进官方公屏和麦位，没有浮层。"],
        ButtonRow(@"设定进房人数并开始…", self, @selector(onWalletGuestCount)),
        ButtonRow(@"再放 10 个进来", self, @selector(onWalletGuestStart)),
        ButtonRow(@"停止进房", self, @selector(onWalletGuestStop)),
        ButtonRow(@"清空观众缓存", self, @selector(onWalletGuestClear)),
    ])];

  } @catch (NSException *e) {
      TLog(ChCrash, @"钱包页刷新异常：%@", e.reason);
  }
}

#pragma mark 进房页

- (UIView *)buildRoomPage {
    UIScrollView *sv = [UIScrollView new];
    sv.alwaysBounceVertical = YES;
    sv.translatesAutoresizingMaskIntoConstraints = NO;

    UIStackView *stack = [UIStackView new];
    stack.tag = 9210;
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

- (UIView *)guestRow:(NSDictionary *)d arrived:(BOOL)arrived {
    UIView *row = [UIView new];
    NSString *nick = d[@"n"];
    if (!nick.length) nick = @"游客";
    uint64_t uid = [d[@"u"] unsignedLongLongValue];
    NSString *sig = d[@"s"];
    if (![sig isKindOfClass:[NSString class]]) sig = @"";

    UILabel *av = RowLabel([nick substringToIndex:1], 14, UIFontWeightSemibold,
                           [UIColor whiteColor]);
    av.textAlignment = NSTextAlignmentCenter;
    av.backgroundColor = [UIColor colorWithRed:0.20 green:0.46 blue:0.92 alpha:1.0];
    av.layer.cornerRadius = 17;
    av.clipsToBounds = YES;
    av.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:av];

    UILabel *nm = RowLabel(nick, 14, UIFontWeightMedium, [UIColor labelColor]);
    nm.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:nm];

    NSString *sub = [NSString stringWithFormat:@"ID %llu%@", uid,
                     sig.length ? [@" · " stringByAppendingString:sig] : @""];
    if (sub.length > 34) sub = [[sub substringToIndex:34] stringByAppendingString:@"…"];
    UILabel *sl = RowLabel(sub, 10.5, UIFontWeightRegular, [UIColor secondaryLabelColor]);
    sl.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:sl];

    NSMutableArray *cs = [NSMutableArray arrayWithArray:@[
        [av.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [av.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [av.widthAnchor constraintEqualToConstant:34],
        [av.heightAnchor constraintEqualToConstant:34],
        [nm.leadingAnchor constraintEqualToAnchor:av.trailingAnchor constant:10],
        [nm.topAnchor constraintEqualToAnchor:row.topAnchor constant:7],
        [sl.leadingAnchor constraintEqualToAnchor:nm.leadingAnchor],
        [sl.topAnchor constraintEqualToAnchor:nm.bottomAnchor constant:1],
        [row.heightAnchor constraintEqualToConstant:48],
    ]];

    if (arrived) {
        UIButton *kick = [UIButton buttonWithType:UIButtonTypeSystem];
        kick.tag = (NSInteger)uid;
        [kick setTitle:@"踢出" forState:UIControlStateNormal];
        kick.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
        [kick setTitleColor:[UIColor systemRedColor] forState:UIControlStateNormal];
        [kick addTarget:self action:@selector(onRoomKick:) forControlEvents:UIControlEventTouchUpInside];
        kick.translatesAutoresizingMaskIntoConstraints = NO;
        [row addSubview:kick];
        [cs addObjectsFromArray:@[
            [kick.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
            [kick.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [nm.trailingAnchor constraintLessThanOrEqualToAnchor:kick.leadingAnchor constant:-8],
            [sl.trailingAnchor constraintLessThanOrEqualToAnchor:kick.leadingAnchor constant:-8],
        ]];
    } else {
        [cs addObjectsFromArray:@[
            [nm.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor],
            [sl.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor],
        ]];
    }
    [NSLayoutConstraint activateConstraints:cs];

    // 有真实头像地址就显示头像，没有才用首字兜底
    NSString *iconURL = d[@"a"];
    if ([iconURL isKindOfClass:[NSString class]] && iconURL.length > 8) {
        UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectZero];
        iv.contentMode = UIViewContentModeScaleAspectFill;
        iv.clipsToBounds = YES;
        iv.layer.cornerRadius = 17;
        iv.backgroundColor = [UIColor colorWithWhite:0.88 alpha:1.0];
        iv.translatesAutoresizingMaskIntoConstraints = NO;
        [row insertSubview:iv belowSubview:nm];
        [NSLayoutConstraint activateConstraints:@[
            [iv.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
            [iv.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [iv.widthAnchor constraintEqualToConstant:34],
            [iv.heightAnchor constraintEqualToConstant:34],
        ]];
        av.hidden = YES;
        TTVAvatarLoad(iconURL, iv);
    }
    return row;
}

- (void)refreshRoomRows {
  @try {
    UIScrollView *sv = (UIScrollView *)_pageRoom;
    if (![sv isKindOfClass:[UIScrollView class]]) return;
    UIStackView *stack = (UIStackView *)[sv viewWithTag:9210];
    if (![stack isKindOfClass:[UIStackView class]]) return;

    for (UIView *v in [stack.arrangedSubviews copy]) {
        [stack removeArrangedSubview:v];
        [v removeFromSuperview];
    }

    NSArray *cache = GuestCacheAll();
    NSArray *arr = GuestArrivedAll();

    [stack addArrangedSubview:Card(@"TT 进房 · 只在本机", @[
        RowLabel([NSString stringWithFormat:@"名单 %lu 位 · 房里 %lu 位 · 目标 %ld 位",
                  (unsigned long)cache.count, (unsigned long)arr.count,
                  (long)GuestTargetCount()],
                 15, UIFontWeightSemibold, [UIColor labelColor]),
        RowLabel(IsInVoiceRoom() ? @"已在语音房间 · 可以开始进房"
                                 : @"当前不在语音房间 · 请先进入一个房间再开始",
                 12.5, UIFontWeightMedium,
                 IsInVoiceRoom() ? [UIColor systemGreenColor] : [UIColor systemOrangeColor]),
        [self walletHint:@"名单是空的。去广场点开别人的主页，右上角点「复制信息」，那个人才会进名单；点几个人就有几个人。进房时随机挑、不重复、一个接一个，到时间自动退出。头像昵称全部来自那个人真实主页，不编数据、不发请求，只是在你手机上看起来像真进来了。"],
        ButtonRow(@"设定进房人数…", self, @selector(onRoomSetCount)),
        ButtonRow([NSString stringWithFormat:@"停留 %ld 秒后自动退出…", (long)GuestStaySeconds()],
                  self, @selector(onRoomSetStay)),
        SwitchRow(@"公屏播报「谁进来了」", @"走官方公屏接口投一条「昵称 进入房间」，渲染跟你看到的一模一样",
                  GuestFeedOn(), 9501, self, @selector(onRoomSwitch:)),
        ButtonRow(@"开始进房", self, @selector(onRoomStart)),
        ButtonRow(@"停止进房", self, @selector(onRoomStop)),
        ButtonRow(@"清空房里的人", self, @selector(onRoomClear)),
        ButtonRow(@"清空进房名单", self, @selector(onRoomClearList)),
    ])];

    NSMutableArray *rows = [NSMutableArray array];
    if (!arr.count) {
        [rows addObject:[self walletHint:@"还没有人进来。点上面的「开始进房」。"]];
    }
    for (NSDictionary *d in arr) [rows addObject:[self guestRow:d arrived:YES]];
    [stack addArrangedSubview:Card(@"正在房间里", rows)];

    NSMutableArray *crows = [NSMutableArray array];
    if (!cache.count) {
        [crows addObject:[self walletHint:@"名单为空。去广场点开别人的主页，右上角有个「复制信息」按钮，点一下这个人就会出现在这里。"]];
    }
    NSUInteger shown = MIN(cache.count, (NSUInteger)40);
    for (NSUInteger i = 0; i < shown; i++) [crows addObject:[self guestRow:cache[i] arrived:NO]];
    if (cache.count > 40) {
        [crows addObject:[self walletHint:[NSString stringWithFormat:
            @"还有 %lu 位没展示（共 %lu 位，进房时会全部参与随机）",
            (unsigned long)(cache.count - 40), (unsigned long)cache.count]]];
    }
    [stack addArrangedSubview:Card(@"已复制的人（进房名单）", crows)];
  } @catch (NSException *e) {
      TLog(ChCrash, @"进房页刷新异常：%@", e.reason);
  }
}

- (void)onRoomSetCount {
    __weak typeof(self) ws = self;
    [self sheetWithTitle:@"进房人数"
                     sub:@"1~500，来多少人完全由你定"
                    text:[NSString stringWithFormat:@"%ld", (long)GuestTargetCount()]
                 numeric:YES choices:nil selected:0
                  onSave:^(NSString *t, NSInteger idx) {
        NSInteger v = [[t stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceAndNewlineCharacterSet]] integerValue];
        GuestSetTarget(v);
        TLog(ChStat, @"进房人数设为 %ld", (long)GuestTargetCount());
        [ws refreshRoomRows];
    }];
}

- (void)onRoomSetStay {
    __weak typeof(self) ws = self;
    [self sheetWithTitle:@"停留多久自动退出"
                     sub:@"秒。10~3600，到点自己走，不用手动清"
                    text:[NSString stringWithFormat:@"%ld", (long)GuestStaySeconds()]
                 numeric:YES choices:nil selected:0
                  onSave:^(NSString *t, NSInteger idx) {
        NSInteger v = [[t stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceAndNewlineCharacterSet]] integerValue];
        GuestSetStay(v);
        TLog(ChStat, @"观众停留时间设为 %ld 秒", (long)GuestStaySeconds());
        [ws refreshRoomRows];
    }];
}

- (void)onRoomStart {
    if (GuestStart(GuestTargetCount())) {
        TLog(ChStat, @"开始进房：目标 %ld 位", (long)GuestTargetCount());
    } else {
        NSString *why = GuestLastError();
        TLog(ChStat, @"进房失败：%@", why.length ? why : @"未知原因");
        [self sheetWithTitle:@"还不能开始" sub:(why ?: @"未知原因") text:nil
                    numeric:NO choices:nil selected:-1 onSave:nil];
    }
    [self refreshRoomRows];
}

- (void)onRoomStop {
    GuestStop();
    [self refreshRoomRows];
}

- (void)onRoomClear {
    GuestKickAll();
    [self refreshRoomRows];
}

- (void)onRoomClearList {
    WalletClearCache();
    [self refreshRoomRows];
}

- (void)onRoomKick:(UIButton *)b {
    GuestKickGuest((uint64_t)b.tag);
    [self refreshRoomRows];
}

- (void)onRoomSwitch:(UISwitch *)s {
    if (s.tag == 9501) GuestSetFeed(s.isOn);
    [self refreshRoomRows];
}

// 一行一个礼物：左边 TT 包内礼物图，右边「名字 + 单价」，点一下直接送
- (UIView *)giftRow:(NSInteger)idx {
    UIView *row = [UIView new];
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.tag = 9400 + idx;
    [b setTitle:WalletGiftTitle((int)idx) forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightRegular];
    [b setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
    b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    UIImage *ic = WalletGiftIcon(idx);
    if (ic) {
        [b setImage:ic forState:UIControlStateNormal];
        b.imageEdgeInsets = UIEdgeInsetsMake(0, 0, 0, 10);
    }
    [b addTarget:self action:@selector(onGiftRowTap:) forControlEvents:UIControlEventTouchUpInside];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:b];
    [NSLayoutConstraint activateConstraints:@[
        [b.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [b.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [b.topAnchor constraintEqualToAnchor:row.topAnchor],
        [b.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
        [row.heightAnchor constraintEqualToConstant:48],
    ]];
    return row;
}

- (void)onGiftRowTap:(UIButton *)b {
    NSInteger idx = b.tag - 9400;
    if (idx < 0 || idx >= WalletGiftCount()) return;
    if (WalletSendGift((int)idx, gWalletGiftCount)) {
        [self refreshWalletRows];
    } else {
        TLog(ChStat, @"伪T豆不够：%@ ×%ld 需要 %@，当前 %@",
             WalletGiftNameOf((int)idx), (long)gWalletGiftCount,
             FmtNum(WalletGiftPriceOf((int)idx) * gWalletGiftCount), FmtNum(WalletCoins()));
    }
}

- (void)onWalletEditCoin {
    __weak typeof(self) ws = self;
    [self sheetWithTitle:@"伪T豆数量"
                     sub:@"只存本机；T豆不是真钱，改多少都不会产生真实消费"
                    text:[NSString stringWithFormat:@"%ld", (long)WalletCoins()]
                 numeric:YES choices:nil selected:0
                  onSave:^(NSString *t, NSInteger idx) {
        NSString *v = [t stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        WalletSetCoins(v.length ? (NSInteger)[v longLongValue] : 0);
        TLog(ChLook, @"伪T豆改为 %@", FmtNum(WalletCoins()));
        [ws refreshWalletRows];
    }];
}

- (void)onWalletEditDiamond {
    __weak typeof(self) ws = self;
    [self sheetWithTitle:@"红钻数量"
                     sub:@"只存本机；红钻不是真钱，改多少都不会产生真实消费"
                    text:[NSString stringWithFormat:@"%ld", (long)WalletDiamond()]
                 numeric:YES choices:nil selected:0
                  onSave:^(NSString *t, NSInteger idx) {
        NSString *v = [t stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        WalletSetDiamond(v.length ? (NSInteger)[v longLongValue] : 0);
        TLog(ChLook, @"红钻改为 %@", FmtNum(WalletDiamond()));
        [ws refreshWalletRows];
    }];
}

- (void)onWalletTopUp {
    WalletTopUp();
    [self refreshWalletRows];
}

- (void)onWalletClear {
    WalletClearAll();
    [self refreshWalletRows];
}

- (void)onWalletPickGift {
    NSMutableArray *names = [NSMutableArray array];
    int n = WalletGiftCount();
    for (int i = 0; i < n; i++) {
        NSString *row = WalletGiftTitle(i);
        if (row.length) [names addObject:row];
    }
    if (!names.count) return;
    __weak typeof(self) ws = self;
    [self sheetWithTitle:@"选择礼物"
                     sub:@"全部本地渲染；不会真的送给谁"
                    text:nil numeric:NO choices:names selected:gWalletGiftIdx
                  onSave:^(NSString *t, NSInteger idx) {
        gWalletGiftIdx = idx;
        TLog(ChStat, @"已选礼物：%@", WalletGiftName());
        [ws refreshWalletRows];
    }];
}

- (void)onWalletEditCount {
    __weak typeof(self) ws = self;
    [self sheetWithTitle:@"连击数量"
                     sub:@"送几个，按单价累加扣伪T豆（1~999）"
                    text:[NSString stringWithFormat:@"%ld", (long)gWalletGiftCount]
                 numeric:YES choices:nil selected:0
                  onSave:^(NSString *t, NSInteger idx) {
        NSInteger n = [t integerValue];
        if (n < 1) n = 1;
        if (n > 999) n = 999;
        gWalletGiftCount = n;
        [ws refreshWalletRows];
    }];
}

- (void)onWalletSend {
    if (WalletSendGift((int)gWalletGiftIdx, gWalletGiftCount)) {
        [self refreshWalletRows];
    } else {
        TLog(ChStat, @"伪T豆不够：这一单要 %@",
             FmtNum(WalletGiftPrice() * gWalletGiftCount));
    }
}

- (void)onWalletBuyRank {
    NSMutableArray *names = [NSMutableArray array];
    for (int i = 1; i < kLookNobleTitleCount; i++) {
        NSString *mark = (gLookNoble >= i) ? @"  · 已拥有" : @"";
        [names addObject:[NSString stringWithFormat:@"%@   %@ T豆%@",
                          LookNobleTitle(i), FmtNum(WalletRankPrice(i)), mark]];
    }
    if (!names.count) return;
    __weak typeof(self) ws = self;
    [self sheetWithTitle:@"购买爵位"
                     sub:@"扣伪T豆；只在本机显示，不会真的开通贵族"
                    text:nil numeric:NO choices:names selected:0
                  onSave:^(NSString *t, NSInteger idx) {
        NSInteger lv = idx + 1;
        if (WalletBuyRank(lv)) {
            TLog(ChLook, @"本机已升到 %@", LookNobleTitle(lv));
        } else {
            TLog(ChLook, @"升 %@ 没成功：伪T豆不够，或已经是同级 / 更高",
                 LookNobleTitle(lv));
        }
        [ws refreshWalletRows];
    }];
}

- (void)onWalletResetRankValue {
    WalletResetNobleValue();
    [self refreshWalletRows];
}

- (void)onWalletResetRankDays {
    __weak typeof(self) ws = self;
    [self sheetWithTitle:@"剩余天数"
                     sub:@"贵族卡上显示的剩余时间（0~3650）"
                    text:[NSString stringWithFormat:@"%ld", (long)gLookNobleDays]
                 numeric:YES choices:nil selected:0
                  onSave:^(NSString *t, NSInteger idx) {
        NSInteger d = [t integerValue];
        if (d < 0) d = 0;
        if (d > 3650) d = 3650;
        WalletResetNobleDays(d);
        [ws refreshWalletRows];
    }];
}

- (void)onWalletMystery7 {
    if (WalletBuyMystery(7, 3000)) TLog(ChLook, @"本机已开通神秘人 7 天");
    else TLog(ChLook, @"伪T豆不够，买不了神秘人");
    [self refreshWalletRows];
}

- (void)onWalletMystery30 {
    if (WalletBuyMystery(30, 10000)) TLog(ChLook, @"本机已开通神秘人 30 天");
    else TLog(ChLook, @"伪T豆不够，买不了神秘人");
    [self refreshWalletRows];
}

- (void)onWalletMysteryOff {
    WalletMysteryOff();
    [self refreshWalletRows];
}

- (void)onWalletGuestCount {
    __weak typeof(self) ws = self;
    NSInteger cap = WalletGuestCacheCount();
    [self sheetWithTitle:@"进房人数"
                     sub:[NSString stringWithFormat:@"缓存里现在有 %ld 位；不够会循环取", (long)cap]
                    text:@"10" numeric:YES choices:nil selected:0
                  onSave:^(NSString *t, NSInteger idx) {
        NSInteger n = [t integerValue];
        if (n < 1) n = 1;
        if (n > 500) n = 500;
        if (WalletStartGuests(n)) TLog(ChStat, @"本地进房：%ld 人", (long)n);
        else TLog(ChStat, @"缓存为空，先去看几个别人的主页再回来");
        [ws refreshWalletRows];
    }];
}

- (void)onWalletGuestStart {
    if (!WalletStartGuests(10)) TLog(ChStat, @"缓存为空，先去看几个别人的主页再回来");
    else TLog(ChStat, @"本地进房：再放 10 个");
    [self refreshWalletRows];
}

- (void)onWalletGuestStop {
    WalletStopGuests();
    [self refreshWalletRows];
}

- (void)onWalletGuestClear {
    WalletClearCache();
    [self refreshWalletRows];
}

@end

#pragma mark - 面板窗口

static BOOL gPanelOpening;
static UIWindow *gPanelWinCached;       // v19：面板窗口只建一次，之后复用
static __weak UIWindow *gPrevKeyWin;    // v19：打开前的 key window，关闭时还回去
static BOOL gPressLive;                 // 长按判定状态（与文件末尾同名 static 是同一变量）

// v19 关键改动：面板「直接显示 / 直接隐藏」，不做任何位移动画，也绝不 makeKeyAndVisible。
//
// 前两版的崩溃 / 卡死根因：
//   1. makeKeyAndVisible 把 key window 抢到面板上。面板一隐藏就没有 key window，
//      App 全局收不到触摸（就是「卡死」），之后 UIKit 切场景/收键盘时直接崩。
//   2. 用 transform 做滑入滑出，关闭后 transform 还停在屏外，
//      下次复用窗口时先看见的是一块屏外视图 —— 表现就是「一闪就没」。
// 现在：只 hidden = NO / YES，不抢 key，transform 恒为 identity，窗口不销毁。
static void HidePanel(void) {
    if (!gPanelWin) return;
    UIWindow *w = gPanelWin;
    gPanelWin = nil;
    @try {
        [w endEditing:YES];                     // 先收键盘，避免键盘窗口悬在隐藏的面板前面
        UIViewController *vc = w.rootViewController;
        if (vc.view) vc.view.transform = CGAffineTransformIdentity;
        w.hidden = YES;
    } @catch (NSException *e) {
        TLog(ChCrash, @"面板隐藏异常：%@", e.reason);
    }
    gPanelWinCached = w;                        // 窗口留着复用，下次不重建
    // 万一 key 被面板拿走（在弹层里点过输入框），把 key 还回房间窗口，
    // 否则全局收不到触摸，看起来就是整个 App 卡死。
    @try {
        UIWindow *kw = gPrevKeyWin;
        if (!kw || kw.isHidden || !kw.windowScene) {
            kw = nil;
            for (UIWindow *x in [UIApplication sharedApplication].windows) {
                if (x == w || x.isHidden || !x.windowScene) continue;
                if (!kw || x.windowLevel < kw.windowLevel) kw = x;
            }
        }
        if (kw && ![kw isKeyWindow]) [kw makeKeyWindow];
    } @catch (NSException *e) {}
    TLog(ChCore, @"面板已关闭（无动画 · 窗口复用）");
}

static void ShowPanel(void) {
    if (gPanelWin || gPanelOpening) return;
    gPanelOpening = YES;
    @try {
        // 键盘窗口层级比面板高，键盘还开着就会盖住面板下半截，看起来像点不动 → 先收键盘
        [[UIApplication sharedApplication] sendAction:@selector(resignFirstResponder)
                                                   to:nil from:nil forEvent:nil];
        UIWindow *key = KeyWin();
        UIWindowScene *scene = key.windowScene;
        if (!scene) {
            // KeyWin 有可能拿到系统键盘/状态栏这类没有 scene 的窗口，
            // 这种情况下退回到 App 自己的任意一个 windowScene，否则建出来的窗口根本不会显示。
            for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
                if ([sc isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)sc; break; }
            }
        }

        UIWindow *w = gPanelWinCached;
        if (!(w && w.rootViewController && w.windowScene && w.windowScene == scene)) {
            w = nil;
            gPanelWinCached = nil;
            if (scene) w = [[UIWindow alloc] initWithWindowScene:scene];
            else       w = [[UIWindow alloc] init];
            if (!w) { TLog(ChCore, @"面板打开失败：建窗口失败"); gPanelOpening = NO; return; }
            w.frame = [UIScreen mainScreen].bounds;
            // 层级压过房间窗口；用 Alert+50 而不是更高，避免和系统键盘/弹窗抢层级
            w.windowLevel = UIWindowLevelAlert + 50;
            w.backgroundColor = [UIColor clearColor];
            w.rootViewController = [TTSPanelVC new];   // viewDidLoad 里的异常由外层 catch 兜住
        }

        gPrevKeyWin = key;
        UIViewController *vc = w.rootViewController;
        if (!vc.view) { TLog(ChCore, @"面板打开失败：视图为空"); gPanelOpening = NO; return; }

        vc.view.transform = CGAffineTransformIdentity;   // 不做滑入：先归位再显示
        w.hidden = NO;                                   // 直接出现，无动画
        [w layoutIfNeeded];                              // 立刻完成一次布局，避免首帧空白
        gPanelWin = w;
        gPanelWinCached = w;
        gPressLive = NO;
        TLog(ChCore, @"面板已显示（直接显示 · 未抢 key · level=%.0f）", w.windowLevel);
    } @catch (NSException *e) {
        TLog(ChCrash, @"面板显示异常：%@", e.reason);
        gPanelWin = nil;
        gPanelWinCached = nil;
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

    // v18：长按改由 -[UIWindow sendEvent:] 统一判定（见 InstallWindowLongPress）。
    // 不再往窗口上挂 UILongPressGestureRecognizer ——
    // 挂上去会和房间里自己的手势抢触摸，而且换窗口后旧识别器还留着，
    // 一次长按触发多次 ShowPanel，表现就是「一闪就没 + 卡死」。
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

#pragma mark - v18 本地钱包 / 本地礼物 / 本地进房 / 本地麦位
//
// 这一整段的所有数字都只活在本机：
//   伪T豆、红钻、本地送礼、本地礼物特效、本地贵族升级、本地神秘人开通、
//   本地进房（观众来自你浏览过的真实主页缓存）、本地麦位与开麦闭麦状态。
//
// 设计红线（写死在代码里）：
//   * 不发任何网络请求，不调用任何 TT 的下单 / 送礼 / 上麦 / 管理接口；
//   * 所有状态只在本机内存 + NSUserDefaults，别人看不到，服务端不知道；
//   * 因此它不会给你真实权益，也不会影响任何人，纯展示。

#define V18_COIN_KEY   @"ttvc_wallet_coin"
#define V18_DIAM_KEY   @"ttvc_wallet_diamond"
#define V18_GUEST_KEY  @"ttvc_guest_cache"      // v22~v24 的自动缓存（已废弃，首次运行就删）
#define V25_COPY_KEY   @"ttvc_copy_pool"        // v25：只存你亲手「复制信息」的人
#define V18_WALLET_VER @"ttvc_wallet_ver"

// ---------------------------------------------------------------- 数字格式

static NSString *FmtNum(NSInteger v) {
    static NSNumberFormatter *fmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [[NSNumberFormatter alloc] init];
        fmt.numberStyle = NSNumberFormatterDecimalStyle;
    });
    NSString *s = [fmt stringFromNumber:@(v)];
    return s.length ? s : [NSString stringWithFormat:@"%ld", (long)v];
}

static NSString *FmtShort(NSInteger v) {
    if (v >= 100000000) return [NSString stringWithFormat:@"%.1f亿", v / 100000000.0];
    if (v >= 10000)     return [NSString stringWithFormat:@"%.1f万", v / 10000.0];
    return FmtNum(v);
}

// ---------------------------------------------------------------- 钱包

static NSInteger gCoins   = -1;   // 伪T豆
static NSInteger gDiamond = -1;   // 红钻

static void WalletLoad(void) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    id c = [u objectForKey:V18_COIN_KEY];
    id d = [u objectForKey:V18_DIAM_KEY];
    if ([c respondsToSelector:@selector(integerValue)]) gCoins = [c integerValue];
    else { gCoins = 999999; [u setObject:@(gCoins) forKey:V18_COIN_KEY]; }
    if ([d respondsToSelector:@selector(integerValue)]) gDiamond = [d integerValue];
    else { gDiamond = 88888; [u setObject:@(gDiamond) forKey:V18_DIAM_KEY]; }
    if (gCoins < 0) gCoins = 0;
    if (gDiamond < 0) gDiamond = 0;
    if ([u integerForKey:V18_WALLET_VER] < 1) {
        // v18 一次性迁移：把「自绘徽章 / 自绘贵族卡」两个浮层关掉。
        // 它们是兜底，之前开着会盖住 TT 原生的会员/贵族图标，看起来就像「插件自己画的」。
        [u setBool:NO forKey:@"ttvc_look_chip"];
        [u setBool:NO forKey:@"ttvc_look_card"];
        [u setInteger:1 forKey:V18_WALLET_VER];
    }
    [u synchronize];
    LookLoad();
}

static void WalletSave(void) {
    if (gCoins < 0) gCoins = 0;
    if (gDiamond < 0) gDiamond = 0;
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u setObject:@(gCoins) forKey:V18_COIN_KEY];
    [u setObject:@(gDiamond) forKey:V18_DIAM_KEY];
    [u synchronize];
}

static BOOL WalletSpendCoins(NSInteger n) {
    if (n <= 0) return NO;
    if (gCoins < n) return NO;
    gCoins -= n;
    WalletSave();
    return YES;
}

// ---------------------------------------------------------------- 贵族：用伪T豆买

// 门槛价（伪T豆），按 TT 的爵位顺序：少爵→男爵→子爵→伯爵→侯爵→公爵→亲王→国王
static const NSInteger kRankPrice[9] = {
    0, 5000, 20000, 60000, 150000, 400000, 1000000, 3000000, 8000000
};

static BOOL RankBuy(NSInteger lv) {
    if (lv <= 0 || lv >= kLookNobleTitleCount) return NO;
    if (gLookNoble >= lv) return NO;
    NSInteger price = kRankPrice[lv];
    if (!WalletSpendCoins(price)) return NO;
    gLookNoble      = lv;
    gLookNobleValue = price + price / 5;      // 贵族值略高于门槛，界面不像刚够线
    gLookNobleDays  = 30;
    LookSetInt(@"ttvc_look_noble", gLookNoble);
    LookSetInt(@"ttvc_look_noble_value", gLookNobleValue);
    LookSetInt(@"ttvc_look_noble_days", gLookNobleDays);
    LookSetStr(@"ttvc_look_noble_bottom", @"已成为贵族");
    LookLoad();
    ApplyLookVisible();
    TLog(ChLook, @"伪T豆购买贵族：%@ · 花费 %@ · 余额 %@",
         LookNobleTitle(lv), FmtNum(price), FmtNum(gCoins));
    return YES;
}

static BOOL MysteryBuy(NSInteger days, NSInteger cost) {
    if (!WalletSpendCoins(cost)) return NO;
    gLookMystery = YES;
    if (gLookMysteryLevel < 1) gLookMysteryLevel = 3;
    gLookNobleDays = days;
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u setBool:YES forKey:@"ttvc_look_mystery"];
    [u setInteger:gLookMysteryLevel forKey:@"ttvc_look_mystery_level"];
    [u setInteger:days forKey:@"ttvc_look_noble_days"];
    [u synchronize];
    LookLoad();
    ApplyLookVisible();
    TLog(ChLook, @"伪T豆开通神秘人：%ld 天 · 花费 %@ · 余额 %@",
         (long)days, FmtNum(cost), FmtNum(gCoins));
    return YES;
}

// ---------------------------------------------------------------- 礼物表
// 图标全部取 TT 包内真名，取不到时退回渐变圆盘，不会白屏。

typedef struct {
    const char *name;
    NSInteger   price;      // 伪T豆单价
    const char *icon;
    const char *desc;
} TTWishGift;

static const TTWishGift kGifts[] = {
    {"小心心",      1, "ic_gift_red_diamond_small", "最轻的问候"},
    {"棒棒糖",     10, "ic_room_gift_tdou",         "甜甜的"},
    {"麦克风",     66, "ic_live_gift",              "想听你唱歌"},
    {"魔法棒",    188, "ic_gift_more",              "变个魔术"},
    {"跑车",      520, "img_gift_354",              "轰一脚油门"},
    {"城堡",     1314, "img_gift_bg",               "给你一座城"},
    {"星河",     5200, "bg_star_gift",              "整片星空"},
    {"火箭",    13140, "img_gift_yingyuan",         "直接上天"},
};
static const int kGiftCount = (int)(sizeof(kGifts) / sizeof(kGifts[0]));

static UIImage *GiftIcon(int idx) {
    if (idx < 0 || idx >= kGiftCount) return nil;
    NSString *n = [NSString stringWithUTF8String:kGifts[idx].icon];
    UIImage *img = nil;
    @try { if (n.length) img = [UIImage imageNamed:n]; } @catch (NSException *e) {}
    return img;
}

// ---------------------------------------------------------------- 礼物特效（纯本地渲染）

@interface TTGiftFx : UIView
+ (instancetype)shared;
- (void)playGiftIndex:(int)idx count:(NSInteger)count sender:(NSString *)sender;
- (void)playEnter:(NSString *)nick;
- (void)playBanner:(NSString *)text icon:(UIImage *)icon tint:(UIColor *)tint;
@end

@implementation TTGiftFx

+ (instancetype)shared {
    static TTGiftFx *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[TTGiftFx alloc] initWithFrame:CGRectZero]; });
    return s;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = [UIColor clearColor];
    // 关键：整层不接收触摸，房间里的点击、滑动、长按照常穿透
    self.userInteractionEnabled = NO;
    self.multipleTouchEnabled = NO;
    return self;
}

- (void)attachIfNeeded {
    UIWindow *kw = KeyWin();
    if (!kw) return;
    if (self.superview != kw) {
        [self removeFromSuperview];
        [kw addSubview:self];
    }
    self.frame = kw.bounds;
    [kw bringSubviewToFront:self];
}

// 飘屏条：从右往左滚，1.8 秒走完
- (void)playBanner:(NSString *)text icon:(UIImage *)icon tint:(UIColor *)tint {
    [self attachIfNeeded];
    CGFloat W = self.bounds.size.width;
    CGFloat H = self.bounds.size.height;
    if (W < 50 || H < 50) return;

    CGFloat barW = 268, barH = 46;
    UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(W, H * 0.16, barW, barH)];
    bar.backgroundColor = [UIColor colorWithWhite:0.04 alpha:0.72];
    bar.layer.cornerRadius = barH / 2.0;
    bar.layer.cornerCurve = kCACornerCurveContinuous;
    bar.layer.borderWidth = 1.0 / [UIScreen mainScreen].scale;
    bar.layer.borderColor = [(tint ?: [UIColor whiteColor]) colorWithAlphaComponent:0.55].CGColor;
    bar.clipsToBounds = YES;

    CGFloat x = 8;
    if (icon) {
        UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake(x, 5, barH - 10, barH - 10)];
        iv.image = icon;
        iv.contentMode = UIViewContentModeScaleAspectFit;
        [bar addSubview:iv];
        x += (barH - 10) + 8;
    } else if (tint) {
        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(x + 6, barH / 2.0 - 5, 10, 10)];
        dot.backgroundColor = tint;
        dot.layer.cornerRadius = 5;
        [bar addSubview:dot];
        x += 24;
    }

    UILabel *lab = [[UILabel alloc] initWithFrame:CGRectMake(x, 0, barW - x - 12, barH)];
    lab.text = text ?: @"";
    lab.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    lab.textColor = [UIColor whiteColor];
    lab.adjustsFontSizeToFitWidth = YES;
    lab.minimumScaleFactor = 0.7;
    [bar addSubview:lab];

    [self addSubview:bar];

    [UIView animateWithDuration:1.8 delay:0 options:UIViewAnimationOptionCurveLinear
                     animations:^{
        bar.frame = CGRectMake(-barW - 12, bar.frame.origin.y, barW, barH);
    } completion:^(BOOL finished) {
        [bar removeFromSuperview];
    }];
}

// 礼物大图：底部弹入 → 上浮 → 缩小淡出
- (void)playGiftIndex:(int)idx count:(NSInteger)count sender:(NSString *)sender {
    [self attachIfNeeded];
    CGFloat W = self.bounds.size.width;
    CGFloat H = self.bounds.size.height;
    if (W < 50 || H < 50) return;
    if (idx < 0 || idx >= kGiftCount) return;

    NSString *gname = [NSString stringWithUTF8String:kGifts[idx].name];
    UIImage *icon = GiftIcon(idx);
    UIColor *tint = [UIColor colorWithRed:1.0 green:0.78 blue:0.24 alpha:1.0];

    NSString *line = (count > 1)
        ? [NSString stringWithFormat:@"%@ 送 %@ ×%ld", (sender ?: @"我"), gname, (long)count]
        : [NSString stringWithFormat:@"%@ 送 %@", (sender ?: @"我"), gname];
    [self playBanner:line icon:icon tint:tint];

    CGFloat side = MIN(W * 0.42, 180);
    UIImageView *big = [[UIImageView alloc] initWithFrame:
        CGRectMake((W - side) / 2.0, H + side * 0.5, side, side)];
    big.contentMode = UIViewContentModeScaleAspectFit;
    if (icon) {
        big.image = icon;
    } else {
        big.backgroundColor = tint;
        big.layer.cornerRadius = side / 2.0;
        big.clipsToBounds = YES;
    }
    big.alpha = 0.0;
    [self addSubview:big];

    UIView *halo = [[UIView alloc] initWithFrame:CGRectInset(big.frame, -side * 0.18, -side * 0.18)];
    halo.backgroundColor = [tint colorWithAlphaComponent:0.22];
    halo.layer.cornerRadius = halo.bounds.size.width / 2.0;
    halo.alpha = 0.0;
    [self insertSubview:halo belowSubview:big];

    CGFloat targetY = H * 0.40;

    [UIView animateWithDuration:0.42 delay:0
         usingSpringWithDamping:0.72 initialSpringVelocity:0.5
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
        big.frame = CGRectMake((W - side) / 2.0, targetY, side, side);
        big.alpha = 1.0;
        halo.frame = CGRectInset(big.frame, -side * 0.18, -side * 0.18);
        halo.layer.cornerRadius = halo.bounds.size.width / 2.0;
        halo.alpha = 1.0;
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:1.15 delay:0.55
             usingSpringWithDamping:1.0 initialSpringVelocity:0.0
                            options:UIViewAnimationOptionCurveEaseInOut
                         animations:^{
            big.frame = CGRectMake((W - side * 1.12) / 2.0,
                                   targetY - side * 0.22, side * 1.12, side * 1.12);
            big.alpha = 0.0;
            halo.alpha = 0.0;
        } completion:^(BOOL f2) {
            [big removeFromSuperview];
            [halo removeFromSuperview];
        }];
    }];

    if (count > 1) {
        UILabel *badge = [[UILabel alloc] initWithFrame:
            CGRectMake(W / 2.0 + side * 0.22, targetY + side * 0.30, side * 0.7, 30)];
        badge.text = [NSString stringWithFormat:@"×%ld", (long)count];
        badge.font = [UIFont monospacedSystemFontOfSize:22 weight:UIFontWeightBold];
        badge.textColor = tint;
        badge.alpha = 0.0;
        [self addSubview:badge];
        [UIView animateWithDuration:0.3 animations:^{ badge.alpha = 1.0; }];
        [UIView animateWithDuration:0.5 delay:2.0 options:0 animations:^{
            badge.alpha = 0.0;
        } completion:^(BOOL f3) { [badge removeFromSuperview]; }];
    }
}

- (void)playEnter:(NSString *)nick {
    UIColor *tint = [UIColor colorWithRed:0.29 green:0.62 blue:1.0 alpha:1.0];
    NSString *line = [NSString stringWithFormat:@"%@ 进入房间", (nick ?: @"游客")];
    [self playBanner:line icon:nil tint:tint];
}

@end

// ---------------------------------------------------------------- 观众缓存（来自真实主页）

static NSMutableDictionary<NSNumber *, NSDictionary *> *gGuestMap;
static NSMutableArray<NSDictionary *> *gArrived;   // 本轮已进房（最新在前）
static NSMutableArray<NSDictionary *> *gPool;      // 本轮还没进过的人（洗过牌）
static NSMutableDictionary<NSNumber *, NSNumber *> *gExpire;  // uid → 到期时刻

static BOOL      gGuestRunning;
static NSInteger gGuestLeft;
static NSInteger gGuestStay   = 180;   // 每人停留多少秒
static NSInteger gGuestTarget = 10;    // 目标进房人数
static BOOL      gGuestFeed   = YES;   // 公屏播报
static BOOL      gGuestCfgLoaded;

static void GuestCacheLoad(void) {
    if (gGuestMap) return;
    gGuestMap = [NSMutableDictionary dictionary];
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    id raw = [u objectForKey:V25_COPY_KEY];
    if ([raw isKindOfClass:[NSArray class]]) {
        for (id d in (NSArray *)raw) {
            if (![d isKindOfClass:[NSDictionary class]]) continue;
            NSNumber *uid = [(NSDictionary *)d objectForKey:@"u"];
            if (![uid isKindOfClass:[NSNumber class]]) continue;
            if (uid.integerValue <= 0) continue;
            gGuestMap[uid] = d;
        }
    }
}

static void GuestCacheSave(void) {
    if (!gGuestMap) return;
    NSMutableArray *arr = [NSMutableArray array];
    for (NSDictionary *d in gGuestMap.allValues) [arr addObject:d];
    while ((NSInteger)arr.count > 400) [arr removeObjectAtIndex:0];
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u setObject:arr forKey:V25_COPY_KEY];
    [u synchronize];
}

static uint64_t tt_myUid(void) {
    // v23：以前用 dispatch_once 缓存，constructor 阶段账号还没登录 → 永久缓存 0，
    // 结果「是不是我」永远判断成「是我」、缓存也会把自己写进去。改成「取到为止」。
    static uint64_t me;
    if (me) return me;
    @try {
        Class um = objc_getClass("TTUserManager");
        if (um) {
            @try {
                me = ((uint64_t (*)(id, SEL))objc_msgSend)((id)um, sel_registerName("myUid"));
            } @catch (NSException *e) {}
        }
        if (!me) {
            NSArray *clsNames = @[@"TTAccountManager", @"TTLoginManager", @"TTUserCenter",
                                  @"TTAppConfig", @"TTGlobalConfig", @"TTAccount"];
            NSArray *sels = @[@"myUid", @"currentUid", @"loginUid", @"uid", @"userId"];
            for (NSString *cn in clsNames) {
                Class c = objc_getClass(cn.UTF8String);
                if (!c) continue;
                for (NSString *sn in sels) {
                    SEL s = sel_registerName(sn.UTF8String);
                    if (!class_respondsToSelector(object_getClass((id)c), s)) continue;
                    @try {
                        id v = ((id (*)(id, SEL))objc_msgSend)((id)c, s);
                        if ([v respondsToSelector:@selector(unsignedLongLongValue)]) {
                            uint64_t x = [v unsignedLongLongValue];
                            if (x) { me = x; break; }
                        }
                    } @catch (NSException *e) {}
                }
                if (me) break;
            }
        }
    } @catch (NSException *e) {}
    return me;
}

// v22：一条缓存记录尽量收全 —— 昵称 / 签名 / 头像地址 / 会员等级 / 贵族等级。
// 任何一个字段更新过就重写，内容没变则一个字都不动（主页列表滚动会调上 万次 setter）。
static void GuestCachePut(uint64_t uid, NSString *nick, NSString *sig,
                          NSString *icon, NSInteger vip, NSInteger noble) {
    if (uid == 0 || nick.length == 0) return;
    GuestCacheLoad();
    // 「自己的主页不算」：跟当前登录 uid 比对，直接丢掉
    uint64_t me = tt_myUid();
    if (me && uid == me) return;

    NSString *sg = sig.length > 46 ? [sig substringToIndex:46] : (sig ?: @"");
    NSString *ic = nil;
    if ([icon isKindOfClass:[NSString class]] && icon.length > 8 &&
        ([icon hasPrefix:@"http://"] || [icon hasPrefix:@"https://"])) {
        ic = icon;
    }
    NSMutableDictionary *d = [@{ @"u": @(uid), @"n": nick, @"s": sg } mutableCopy];
    if (ic.length)      d[@"a"]  = ic;
    if (vip > 0)        d[@"v"]  = @(vip);
    if (noble > 0)      d[@"no"] = @(noble);

    NSDictionary *old = gGuestMap[@(uid)];
    if (old && [old isEqualToDictionary:d]) return;

    // 旧记录里有头像、这次没带（有些页面只回昵称）→ 保留旧的，别把好数据冲掉
    if (old) {
        if (!d[@"a"] && old[@"a"])   d[@"a"]  = old[@"a"];
        if (!d[@"v"] && old[@"v"])   d[@"v"]  = old[@"v"];
        if (!d[@"no"] && old[@"no"]) d[@"no"] = old[@"no"];
        if (!sg.length && old[@"s"]) d[@"s"]  = old[@"s"];
    }

    BOOL isNew = (old == nil);
    gGuestMap[@(uid)] = d;
    GuestCacheSave();       // 访问主页是低频动作，直接落盘，切页面立刻能看到
    if (isNew) {
        TLog(ChStat, @"已缓存一个主页：%@（ID %llu）· 库里共 %lu 位",
             nick, uid, (unsigned long)gGuestMap.count);
    }
}

static void GuestCacheAdd(uint64_t uid, NSString *nick, NSString *sig) {
    GuestCachePut(uid, nick, sig, nil, 0, 0);
}

// ---------------------------------------------------------------- v25 手动复制
//
// 这里原来是一整套「自动缓存」：把 3 万多个类全扫一遍，凡是带 setUid: 的数据模型
// 就把 setUid:/setNickName:/setIcon: … 全挂上，靠 setter 被调用来偷偷收集。
// 两个致命问题：
//   ① 全类扫描 + 大批 setter hook 都在主线程，登录/切页时会明显卡一下；
//   ② 收进来的是「你浏览过的人」，不是你真想放进去的人，结果名单里一堆不相干的人。
// v25 整段删除，改成只认你亲手点「复制信息」的那一个。

static id TTVKVCObj(id obj, NSArray *keys) {
    for (NSString *k in keys) {
        @try {
            id v = [obj valueForKey:k];
            if (v && ![v isKindOfClass:[NSNull class]]) return v;
        } @catch (NSException *e) {}
    }
    return nil;
}

static NSString *TTVStrAt(id obj, NSArray *keys) {
    id v = TTVKVCObj(obj, keys);
    if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) return (NSString *)v;
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v description];
    return nil;
}

static long long TTVLLAt(id obj, NSArray *keys) {
    id v = TTVKVCObj(obj, keys);
    if ([v respondsToSelector:@selector(longLongValue)]) return [v longLongValue];
    if ([v isKindOfClass:[NSString class]]) return strtoll([(NSString *)v UTF8String], NULL, 10);
    return 0;
}

// ---------------------------------------------------------------- 设置项

static void GuestCfgLoad(void) {
    if (gGuestCfgLoaded) return;
    gGuestCfgLoaded = YES;
    @try {
        NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
        NSInteger st = [u integerForKey:@"ttvc_guest_stay"];
        if (st >= 10 && st <= 3600) gGuestStay = st;
        NSInteger tg = [u integerForKey:@"ttvc_guest_target"];
        if (tg >= 1 && tg <= 500) gGuestTarget = tg;
        if ([u objectForKey:@"ttvc_guest_feed"] != nil) {
            gGuestFeed = [u boolForKey:@"ttvc_guest_feed"];
        }
    } @catch (NSException *e) {}
}

static NSInteger GuestStaySeconds(void) { GuestCfgLoad(); return gGuestStay; }
static void GuestSetStay(NSInteger sec) {
    GuestCfgLoad();
    gGuestStay = MAX((NSInteger)10, MIN((NSInteger)3600, sec));
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u setInteger:gGuestStay forKey:@"ttvc_guest_stay"];
    [u synchronize];
}
static NSInteger GuestTargetCount(void) { GuestCfgLoad(); return gGuestTarget; }
static void GuestSetTarget(NSInteger n) {
    GuestCfgLoad();
    gGuestTarget = MAX((NSInteger)1, MIN((NSInteger)500, n));
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u setInteger:gGuestTarget forKey:@"ttvc_guest_target"];
    [u synchronize];
}
static BOOL GuestFeedOn(void) { GuestCfgLoad(); return gGuestFeed; }
static void GuestSetFeed(BOOL on) {
    GuestCfgLoad();
    gGuestFeed = on;
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u setBool:on forKey:@"ttvc_guest_feed"];
    [u synchronize];
}

// ---------------------------------------------------------------- 列表 / 踢人

static NSArray<NSDictionary *> *GuestCacheAll(void) {
    GuestCacheLoad();
    NSArray *arr = [gGuestMap.allValues sortedArrayUsingComparator:
        ^NSComparisonResult(id x, id y) {
            uint64_t ux = [(NSNumber *)((NSDictionary *)x)[@"u"] unsignedLongLongValue];
            uint64_t uy = [(NSNumber *)((NSDictionary *)y)[@"u"] unsignedLongLongValue];
            if (ux == uy) return NSOrderedSame;
            return (ux < uy) ? NSOrderedAscending : NSOrderedDescending;
        }];
    return arr ?: @[];
}

static NSArray<NSDictionary *> *GuestArrivedAll(void) {
    return gArrived ? [gArrived copy] : @[];
}

// 浮层已经删了。麦位是每次调用 -membersOnMic 时现场算的，这里不需要做任何事；
// 留着这个名字是为了不改动一堆调用点。
static void GuestHudReload(void) {
}

static void GuestRemoveUid(uint64_t uid, NSString *why) {
    if (!gArrived) return;
    for (NSInteger i = (NSInteger)gArrived.count - 1; i >= 0; i--) {
        if ([gArrived[(NSUInteger)i][@"u"] unsignedLongLongValue] == uid) {
            NSString *n = gArrived[(NSUInteger)i][@"n"];
            [gArrived removeObjectAtIndex:(NSUInteger)i];
            TLog(ChStat, @"本地退房：%@（%@）", n.length ? n : @"游客", why ?: @"");
        }
    }
    [gExpire removeObjectForKey:@(uid)];
}

static void GuestKickGuest(uint64_t uid) {
    GuestRemoveUid(uid, @"被踢出");
    GuestHudReload();
}

static void GuestKickAll(void) {
    if (gArrived.count) TLog(ChStat, @"清空房里 %lu 位本地观众", (unsigned long)gArrived.count);
    [gArrived removeAllObjects];
    [gExpire removeAllObjects];
    [gPool removeAllObjects];
    GuestStop();
    GuestHudReload();
}

static void GuestResetPool(void) {
    [gPool removeAllObjects];
}

// 每秒检查一次：到时间的人自己走
static void GuestExpireTick(void) {
    @autoreleasepool {
        if (gExpire.count) {
            NSTimeInterval now = CFAbsoluteTimeGetCurrent();
            NSMutableArray<NSNumber *> *dead = [NSMutableArray array];
            for (NSNumber *k in [gExpire copy]) {
                if ([gExpire[k] doubleValue] <= now) [dead addObject:k];
            }
            for (NSNumber *k in dead) {
                GuestRemoveUid(k.unsignedLongLongValue, @"停留时间到");
            }
            if (dead.count) GuestHudReload();
        }
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ GuestExpireTick(); });
}

static void InstallRoomNativeHook(void);   // 实现见「v24 原生进房」段

static void InstallGuestEngine(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    GuestCacheLoad();
    GuestCfgLoad();
    if (!gArrived) gArrived = [NSMutableArray array];
    if (!gPool) gPool = [NSMutableArray array];
    if (!gExpire) gExpire = [NSMutableDictionary dictionary];
    GuestExpireTick();
    InstallRoomNativeHook();
}

// ---------------------------------------------------------------- 进房

static void GuestTick(void);
static BOOL IsInVoiceRoom(void);

// ---------------------------------------------------------------- v24 原生进房
//
// 这一版把浮层全部删掉了。进房的人不再由我们往窗口上画任何东西，而是把数据塞进
// TT 自己的数据流，让官方的公屏 / 麦位用它们自己的 cell、布局、动画去渲染。
// 全程不发任何网络请求 —— 服务器那边什么都没发生，只有本机看起来跟真人进房一样。
//
// 落点（从 6.90.0 的符号表里找的）：
//   RealTimeVoiceMessageControl  -addMsgToDealMessages:   公屏消息唯一的投递入口
//   RealTimeMicControl           -membersOnMic            麦位上的人
// 做法：先等官方自己投进来一条「XX 进入房间」，把这条消息当样本；之后每来一个本地
// 观众，就克隆这份样本、把里面的用户模型换成缓存里的真人，再走同一个入口投进去。
// 因为是同一个类、同一套布局代码，渲染结果和真人进房完全一致。

// TT 的公屏控件没有公开头文件，这里只为了通过编译期检查
@protocol TTVMsgControlLike <NSObject>
- (void)addMsgToDealMessages:(id)msg;
@end

static __weak id        gNatMsgCtl;     // RealTimeVoiceMessageControl 实例
static __weak id        gNatMicCtl;     // RealTimeMicControl 实例
static id               gNatEnterTpl;   // 官方的「进入房间」消息样本
static NSMutableArray  *gNatKeep;       // object_setIvar 写进去的对象要保持存活
static BOOL             gNatInstalled;
static BOOL             gNatLoggedMsg;
static BOOL             gNatLoggedNoTpl;

static BOOL TTVHas(id o, const char *sel) {
    return o && [o respondsToSelector:sel_registerName(sel)];
}

static void TTVKeep(id o) {
    if (!o) return;
    if (!gNatKeep) gNatKeep = [NSMutableArray array];
    if (gNatKeep.count > 800) [gNatKeep removeObjectAtIndex:0];
    [gNatKeep addObject:o];
}

// 取一个对象自身声明（含父类）的「对象类型」实例变量
static void TTVCollectIvars(id obj, NSMutableArray *out) {
    if (!obj || !out) return;
    for (Class c = object_getClass(obj); c && c != [NSObject class]; c = class_getSuperclass(c)) {
        unsigned int n = 0;
        Ivar *ivs = class_copyIvarList(c, &n);
        if (!ivs) continue;
        for (unsigned int i = 0; i < n; i++) {
            const char *t = ivar_getTypeEncoding(ivs[i]);
            if (!t || t[0] != '@') continue;
            @try {
                id v = object_getIvar(obj, ivs[i]);
                if (v) [out addObject:v];
            } @catch (NSException *e) {}
        }
        free(ivs);
    }
}

// 对象图里有没有这段文字（用来认出「进入房间」消息）
static BOOL TTVObjectTreeHasText(id obj, NSString *needle, int depth) {
    if (!obj || depth < 0) return NO;
    if ([obj isKindOfClass:[NSString class]])
        return [(NSString *)obj rangeOfString:needle].location != NSNotFound;
    if ([obj isKindOfClass:[NSAttributedString class]])
        return [[(NSAttributedString *)obj string] rangeOfString:needle].location != NSNotFound;
    NSMutableArray *kids = [NSMutableArray array];
    TTVCollectIvars(obj, kids);
    for (id k in kids) {
        if (TTVObjectTreeHasText(k, needle, depth - 1)) return YES;
    }
    return NO;
}

// 找「同时有 uid 和昵称」的对象 —— 就是这条消息里挂着的用户模型
static id TTVFindUserModel(id root, int maxDepth) {
    if (!root) return nil;
    NSMutableArray *q   = [NSMutableArray arrayWithObject:root];
    NSMutableArray *dep = [NSMutableArray arrayWithObject:@0];
    NSMutableSet *seen = [NSMutableSet setWithObject:
                          [NSValue valueWithPointer:(__bridge void *)root]];
    int budget = 400;
    for (NSUInteger i = 0; i < q.count && budget > 0; i++) {
        id cur = q[i];
        int d = [dep[i] intValue];
        if (i > 0 &&
            (TTVHas(cur, "uid") || TTVHas(cur, "userId")) &&
            (TTVHas(cur, "nickName") || TTVHas(cur, "nick"))) {
            return cur;
        }
        if (d >= maxDepth) continue;
        NSMutableArray *kids = [NSMutableArray array];
        TTVCollectIvars(cur, kids);
        for (id k in kids) {
            if (--budget <= 0) break;
            NSValue *pv = [NSValue valueWithPointer:(__bridge void *)k];
            if ([seen containsObject:pv]) continue;
            [seen addObject:pv];
            [q addObject:k];
            [dep addObject:@(d + 1)];
        }
    }
    return nil;
}

// 把克隆体里指向旧用户模型的指针换成新的
static void TTVReplaceIvarPointer(id obj, id from, id to) {
    if (!obj || !from || !to) return;
    for (Class c = object_getClass(obj); c && c != [NSObject class]; c = class_getSuperclass(c)) {
        unsigned int n = 0;
        Ivar *ivs = class_copyIvarList(c, &n);
        if (!ivs) continue;
        for (unsigned int i = 0; i < n; i++) {
            const char *t = ivar_getTypeEncoding(ivs[i]);
            if (!t || t[0] != '@') continue;
            @try {
                if (object_getIvar(obj, ivs[i]) == from) {
                    object_setIvar(obj, ivs[i], to);
                    TTVKeep(to);
                }
            } @catch (NSException *e) {}
        }
        free(ivs);
    }
}

// ---------------------------------------------------------------- v25 克隆与身份替换
//
// v24 播报出来全是「我 进入房间」，根因在这里：
//   * TT 的消息对象是不可变的，`[msg copy]` 直接 return self（同一个对象）。
//     我们以为克隆了很多条，其实只是把**同一条「我进入房间」**插了 N 遍；
//   * 这些消息类是 Swift 写的，`class_copyIvarList` 拿到的是空的，
//     所以「把里面的用户模型换成缓存观众」这一步根本没生效。
// v25 的做法：
//   1) 敢拿不到独立对象，就按实例大小整段 memcpy 一份（Swift 类没有 objc ivar，只能这么拷）；
//   2) 在拷贝体的内存里把「我的 uid」按值扫一遍换成目标 uid；
//   3) 再挂 RealTimeVoiceMessageHandler，让它在给这条消息拼昵称时直接吐出目标昵称。
// 三条一起上，无论官方是「按 uid 查名字」还是「用消息里存的昵称」，都只会显示目标人。

static NSMutableArray *gNatRawClones;          // memcpy 出来的独立对象：不释放，防内部引用被过度 release
static NSMutableDictionary<NSValue *, NSDictionary *> *gOursMsgs;   // 我们插进去的消息 → 目标资料
static NSMutableDictionary<NSNumber *, NSDictionary *> *gOursByUid; // 目标 uid → 资料

static BOOL TTVIsRawClone(id o) {
    if (!o || !gNatRawClones) return NO;
    return [gNatRawClones containsObject:o];
}

static void TTVMarkOurs(id msg, NSDictionary *d) {
    if (!msg || ![d isKindOfClass:[NSDictionary class]]) return;
    if (!gOursMsgs) gOursMsgs = [NSMutableDictionary dictionary];
    if (gOursMsgs.count > 600) [gOursMsgs removeAllObjects];
    gOursMsgs[[NSValue valueWithPointer:(__bridge void *)msg]] = d;
}

// 消息对象可能在官方内部被换成另一个实例（copy / 重建）。
// 所以除了按指针查，还要按「消息里带的 uid」查 —— 我们改过的 uid 就是目标观众。
static NSDictionary *TTVOursByUid(id msg) {
    if (!msg || !gOursMsgs.count) return nil;
    uint64_t uid = 0;
    for (NSString *k in @[@"uid", @"userId", @"senderUid", @"fromUid", @"uid64"]) {
        @try {
            id v = [msg valueForKey:k];
            if ([v respondsToSelector:@selector(unsignedLongLongValue)]) {
                uid = [v unsignedLongLongValue];
                if (uid) break;
            }
        } @catch (NSException *e) {}
    }
    if (!uid) return nil;
    NSDictionary *d = gOursMsgs[@(uid)];
    return d;
}

static NSDictionary *TTVOursOf(id msg) {
    if (!msg || !gOursMsgs.count) return nil;
    NSDictionary *d = gOursMsgs[[NSValue valueWithPointer:(__bridge void *)msg]];
    if (d) return d;
    return TTVOursByUid(msg);
}

// 我的昵称（拼接「我 进入房间」那种成品字符串要用）
static NSString *tt_myNick(void) {
    static NSString *nk;
    if (nk.length) return nk;
    @try {
        Class um = objc_getClass("TTUserManager");
        if (um) {
            for (NSString *sn in @[@"myNickName", @"myNick", @"nickName"]) {
                SEL sel = sel_registerName(sn.UTF8String);
                if (!class_respondsToSelector(object_getClass((id)um), sel)) continue;
                id v = ((id (*)(id, SEL))objc_msgSend)((id)um, sel);
                if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) {
                    nk = v;
                    return nk;
                }
            }
        }
    } @catch (NSException *e) {}
    return nil;
}

// 造一条属于我们自己的消息对象。
//
// v24 用 [msg copy] 克隆，结果复制出来还是同一条「我进入房间」——
// TT 的消息模型是不可变的，copy 直接 return self，于是公屏上刷出 5 条一模一样的「我」。
// v25 换思路：拿官方模板的**类**，用 alloc/init 造一个全新对象，
// 再把模板里的字段一个一个搬过来（KVC 读写），最后把 uid / 昵称 / 头像换成目标观众。
// 这样每条消息都是独立对象，昵称也各不相同。
static id TTVCloneObject(id src) {
    if (!src) return nil;
    Class cls = object_getClass(src);
    if (!cls) return nil;

    id dst = nil;
    @try {
        dst = [[cls alloc] init];
    } @catch (NSException *e) { dst = nil; }
    if (!dst) {
        // 有些类 init 不可用，退回 class_createInstance
        @try { dst = class_createInstance(cls, 0); } @catch (NSException *e) { return nil; }
    }
    if (!dst) return nil;

    // 把模板的字段全搬过来
    NSArray *keys = nil;
    @try {
        keys = [dst allKeys];              // TT 的 protobuf 模型有 allKeys
    } @catch (NSException *e) { keys = nil; }
    if (keys.count) {
        for (NSString *k in keys) {
            @try {
                id v = [src valueForKey:k];
                if (v && ![v isKindOfClass:[NSNull class]]) [dst setValue:v forKey:k];
            } @catch (NSException *e) {}
        }
    } else {
        // 没有 allKeys：枚举模板类的 setter 名，逐个搬
        unsigned int n = 0;
        Method *ms = class_copyMethodList(cls, &n);
        for (unsigned int i = 0; i < n; i++) {
            const char *sn = sel_getName(method_getName(ms[i]));
            if (strncmp(sn, "set", 3) != 0) continue;
            const char *enc = method_getTypeEncoding(ms[i]);
            if (!enc || enc[0] != 'v') continue;
            if (enc[3] != '@') continue;                 // 只搬对象参数
            NSString *selName = [NSString stringWithUTF8String:sn];
            NSString *key = [selName substringFromIndex:3];
            key = [key substringToIndex:key.length - 1];  // 去掉冒号
            if (!key.length) continue;
            @try {
                id v = [src valueForKey:key];
                if (v && ![v isKindOfClass:[NSNull class]]) [dst setValue:v forKey:key];
            } @catch (NSException *e) {}
        }
        free(ms);
    }

    if (!gNatRawClones) gNatRawClones = [NSMutableArray array];
    [gNatRawClones addObject:dst];      // 强持有，别让官方提前释放
    return dst;
}

// 在拷贝体的内存里按值把「我的 uid」换成目标 uid。
// 只扫 8 字节对齐的字，先试 64 位再试其中的两个 32 位 —— uid 在 TT 里这两种宽度都有。
static void TTVPatchUidRaw(id clone, uint64_t myUid, uint64_t target) {
    if (!clone || !myUid || !target || myUid == target) return;
    Class cls = object_getClass(clone);
    size_t sz = 0;
    @try { sz = class_getInstanceSize(cls); } @catch (NSException *e) { return; }
    if (sz < 8 || sz > 8192) return;
    uint8_t *p = (uint8_t *)(__bridge void *)clone;
    for (size_t off = sizeof(void *); off + 8 <= sz; off += 8) {
        uint64_t v = 0;
        memcpy(&v, p + off, 8);
        if (v == myUid) { memcpy(p + off, &target, 8); continue; }
        uint32_t h = 0, l = 0;
        memcpy(&h, p + off, 4);
        if ((uint64_t)h == myUid) {
            uint32_t t = (uint32_t)target;
            memcpy(p + off, &t, 4);
        }
        memcpy(&l, p + off + 4, 4);
        if ((uint64_t)l == myUid) {
            uint32_t t = (uint32_t)target;
            memcpy(p + off + 4, &t, 4);
        }
    }
}

// 把一个缓存观众（uid / 昵称 / 头像）写进 TT 的用户模型（ObjC 模型走这条）
static void TTVSetUserFields(id user, NSDictionary *d) {
    if (!user || ![d isKindOfClass:[NSDictionary class]]) return;
    uint64_t uid = [d[@"u"] unsignedLongLongValue];
    NSString *nick = d[@"n"];
    NSString *icon = d[@"a"];

    if (uid) {
        for (NSString *k in @[@"uid", @"userId", @"uid64"]) {
            @try { [user setValue:@(uid) forKey:k]; break; } @catch (NSException *e) {}
        }
    }
    if ([nick isKindOfClass:[NSString class]] && nick.length) {
        for (NSString *k in @[@"nickName", @"nick", @"name"]) {
            @try { [user setValue:nick forKey:k]; break; } @catch (NSException *e) {}
        }
    }
    if ([icon isKindOfClass:[NSString class]] && icon.length > 8) {
        for (NSString *k in @[@"icon", @"headIcon", @"avatar", @"faceUrl"]) {
            @try { [user setValue:icon forKey:k]; break; } @catch (NSException *e) {}
        }
    }
}

// 直接对着消息对象试 KVC（Swift 类只要属性是 @objc dynamic 就能写进去）
static void TTVTrySetFieldsOnMsg(id msg, NSDictionary *d) {
    if (!msg || ![d isKindOfClass:[NSDictionary class]]) return;
    uint64_t uid = [d[@"u"] unsignedLongLongValue];
    NSString *nick = d[@"n"];
    NSString *icon = d[@"a"];
    if (uid) {
        for (NSString *k in @[@"uid", @"userId", @"senderUid", @"fromUid"]) {
            @try { [msg setValue:@(uid) forKey:k]; } @catch (NSException *e) {}
        }
    }
    if ([nick isKindOfClass:[NSString class]] && nick.length) {
        for (NSString *k in @[@"nickName", @"nick", @"senderNick", @"fromNick", @"userName"]) {
            @try { [msg setValue:nick forKey:k]; } @catch (NSException *e) {}
        }
    }
    if ([icon isKindOfClass:[NSString class]] && icon.length > 8) {
        for (NSString *k in @[@"icon", @"headIcon", @"avatar", @"faceUrl", @"senderIcon"]) {
            @try { [msg setValue:icon forKey:k]; } @catch (NSException *e) {}
        }
    }
}

// 成品字符串里的旧昵称替换（ObjC 模型 + 字符串字段）
static void TTVReplaceStringIn(id obj, NSString *oldS, NSString *newS, int depth) {
    if (!obj || depth < 0 || !oldS.length || !newS.length) return;
    for (Class c = object_getClass(obj); c && c != [NSObject class]; c = class_getSuperclass(c)) {
        unsigned int n = 0;
        Ivar *ivs = class_copyIvarList(c, &n);
        if (!ivs) continue;
        for (unsigned int i = 0; i < n; i++) {
            const char *t = ivar_getTypeEncoding(ivs[i]);
            if (!t || t[0] != '@') continue;
            @try {
                id v = object_getIvar(obj, ivs[i]);
                if (!v) continue;
                if ([v isKindOfClass:[NSString class]]) {
                    NSString *sv = (NSString *)v;
                    if ([sv rangeOfString:oldS].location != NSNotFound) {
                        NSString *nw = [sv stringByReplacingOccurrencesOfString:oldS withString:newS];
                        object_setIvar(obj, ivs[i], nw);
                        TTVKeep(nw);
                    }
                } else if ([v isKindOfClass:[NSAttributedString class]]) {
                    NSAttributedString *as = (NSAttributedString *)v;
                    if ([[as string] rangeOfString:oldS].location != NSNotFound) {
                        NSMutableAttributedString *ms = [as mutableCopy];
                        [[ms mutableString] replaceOccurrencesOfString:oldS withString:newS
                                                            options:0
                                                              range:NSMakeRange(0, ms.length)];
                        object_setIvar(obj, ivs[i], ms);
                        TTVKeep(ms);
                    }
                } else if (depth > 0) {
                    TTVReplaceStringIn(v, oldS, newS, depth - 1);
                }
            } @catch (NSException *e) {}
        }
        free(ivs);
    }
}

// 拼一条「目标昵称」的富文本，属性沿用官方原来那份（字号 / 颜色 / 描边都一致）
static NSAttributedString *TTVNickAttributed(NSString *nick, NSAttributedString *base) {
    if (![nick isKindOfClass:[NSString class]] || !nick.length) return base;
    NSMutableAttributedString *m = [[NSMutableAttributedString alloc] initWithString:nick];
    if ([base isKindOfClass:[NSAttributedString class]] && base.length) {
        NSDictionary *attrs = nil;
        @try { attrs = [base attributesAtIndex:0 effectiveRange:NULL]; } @catch (NSException *e) { attrs = nil; }
        if (attrs) [m setAttributes:attrs range:NSMakeRange(0, m.length)];
    }
    return m;
}

// 麦位：把缓存观众补进「麦上的人」，让官方自己排版头像
static NSArray *TTVInjectMembers(NSArray *orig);

// ---------------------------------------------------------------- v25 「是我吗」判定
//
// 截图里公屏那条写的是「我 进入房间」，而不是目标观众的昵称。
// 真因找到了：TT 判断「这条消息是不是我自己发的」用的是
//   TTUserManager +isMeUid:   ← 消息里的 uid 跟我的 uid 一比，一样就显示「我」
// 我们把消息里的 uid 换成目标观众后，如果这个判定仍然返回 YES，
// 官方就还是按「我自己进房」渲染，名字写死成「我」。
// 所以这里要让「我们插进去的 uid」永远不被认成自己。

static BOOL TTVIsOurUid(uint64_t uid) {
    if (!uid || !gOursByUid.count) return NO;
    return (gOursByUid[@(uid)] != nil);
}

static BOOL gIsMeHooked;

static void InstallIsMeUidHook(void) {
    if (gIsMeHooked) return;
    Class um = objc_getClass("TTUserManager");
    if (!um) {
        // TTUserManager 可能还没加载 —— 稍后再试
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try { InstallIsMeUidHook(); } @catch (NSException *e) {}
        });
        return;
    }

    // +isMeUid: (uint32)
    SEL s = sel_registerName("isMeUid:");
    Method m = class_getInstanceMethod(um, s);
    if (m) {
        IMP orig = method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^BOOL(id self_, uint32_t uid) {
            if (TTVIsOurUid((uint64_t)uid)) return NO;
            return ((BOOL (*)(id, SEL, uint32_t))orig)(self_, s, uid);
        }));
        TLog(ChStat, @"原生进房：uid 归属判定已接管");
    }

    // +isTheSameOne:other:  (两个 uid 比)
    SEL s2 = sel_registerName("isTheSameOne:other:");
    Method m2 = class_getInstanceMethod(um, s2);
    if (m2) {
        IMP orig2 = method_getImplementation(m2);
        method_setImplementation(m2, imp_implementationWithBlock(^BOOL(id self_, uint32_t a, uint32_t b) {
            if (TTVIsOurUid((uint64_t)a) || TTVIsOurUid((uint64_t)b)) return NO;
            return ((BOOL (*)(id, SEL, uint32_t, uint32_t))orig2)(self_, s2, a, b);
        }));
    }
    gIsMeHooked = YES;
}

static void InstallRoomNativeHook(void) {
    if (gNatInstalled) return;
    gNatInstalled = YES;
    InstallIsMeUidHook();

    Class msgCls = objc_getClass("RealTimeVoiceMessageControl");
    if (msgCls) {
        SEL sel = sel_registerName("addMsgToDealMessages:");
        Method m = class_getInstanceMethod(msgCls, sel);
        if (m) {
            IMP orig = method_getImplementation(m);
            method_setImplementation(m, imp_implementationWithBlock(^(id self_, id msg) {
                gNatMsgCtl = self_;
                @try {
                    BOOL mine = (TTVOursOf(msg) != nil);
                    if (msg && !mine && !gNatLoggedMsg) {
                        gNatLoggedMsg = YES;
                        TLog(ChStat, @"原生进房：已接管公屏投递（消息体 %@）",
                             NSStringFromClass([msg class]));
                    }
                    if (!mine && !gNatEnterTpl && msg && TTVObjectTreeHasText(msg, @"进入", 3)) {
                        gNatEnterTpl = msg;
                        TLog(ChStat, @"原生进房：已抓到官方「进入房间」消息样本，可以开始进房");
                    }
                } @catch (NSException *e) {}
                ((void (*)(id, SEL, id))orig)(self_, sel, msg);
            }));
            TLog(ChStat, @"原生进房：公屏接口已就位");
        } else {
            TLog(ChStat, @"原生进房：没找到 addMsgToDealMessages:（版本可能改了）");
        }
    } else {
        TLog(ChStat, @"原生进房：没找到 RealTimeVoiceMessageControl");
    }

    // ---------------------------------------------------------------- 昵称接管
    //
    // 截图里公屏刷出来的是 5 条一模一样的「我 进入房间」。两个原因叠加：
    //   ① 消息体是不可变的，copy 拿回来的还是同一条，于是同一条被插了 5 遍；
    //   ② 「我」这个字是 TT 自己写死的 —— 它按消息里的 uid 判断「是不是我自己」，
    //      是的话就显示「我」，不是的话才去查这个人的昵称。
    // 所以光改昵称字段没用，必须在**它取名字的那一步**接管。
    // 落点（6.90.0 符号表里挖到的）：
    //   -getVestOrNickFromMessage:   取名字的地方，返回 NSString
    //   -handleNickName:maxCount:     名字再加工
    //   -attributedName:              拼成富文本
    //   -dealForEnterRoomMsg:         「XX 进入房间」这条系统消息的专用入口
    // 四处一起上，无论官方走哪条分支，都只会显示目标观众的昵称。
    Class hc = objc_getClass("RealTimeVoiceMessageHandler");
    if (hc) {
        // 1) 取名字的直接入口
        for (NSString *sn in @[@"getVestOrNickFromMessage:"]) {
            SEL s = sel_registerName(sn.UTF8String);
            Method m = class_getInstanceMethod(hc, s);
            if (!m) continue;
            IMP orig = method_getImplementation(m);
            method_setImplementation(m, imp_implementationWithBlock(^id(id self_, id msg) {
                NSDictionary *d = TTVOursOf(msg);
                if (!d) return ((id (*)(id, SEL, id))orig)(self_, s, msg);
                NSString *nick = d[@"n"];
                if ([nick isKindOfClass:[NSString class]] && nick.length) return nick;
                return ((id (*)(id, SEL, id))orig)(self_, s, msg);
            }));
        }
        // 2) 名字加工：带 maxCount 的那个
        {
            SEL s = sel_registerName("handleNickName:maxCount:");
            Method m = class_getInstanceMethod(hc, s);
            if (m) {
                IMP orig = method_getImplementation(m);
                method_setImplementation(m, imp_implementationWithBlock(^id(id self_, id msg, unsigned long long max) {
                    NSDictionary *d = TTVOursOf(msg);
                    if (!d) return ((id (*)(id, SEL, id, unsigned long long))orig)(self_, s, msg, max);
                    NSString *nick = d[@"n"];
                    if (![nick isKindOfClass:[NSString class]] || !nick.length)
                        return ((id (*)(id, SEL, id, unsigned long long))orig)(self_, s, msg, max);
                    if (max > 0 && nick.length > max)
                        nick = [[nick substringToIndex:(NSUInteger)max]
                                stringByAppendingString:@"…"];
                    return nick;
                }));
            }
        }
        // 3) 富文本昵称
        {
            SEL an = sel_registerName("attributedName:");
            Method hm = class_getInstanceMethod(hc, an);
            if (hm) {
                IMP horig = method_getImplementation(hm);
                method_setImplementation(hm, imp_implementationWithBlock(^id(id self_, id msg) {
                    NSDictionary *d = TTVOursOf(msg);
                    if (!d) return ((id (*)(id, SEL, id))horig)(self_, an, msg);
                    id base = nil;
                    @try { base = ((id (*)(id, SEL, id))horig)(self_, an, msg); } @catch (NSException *e) {}
                    return TTVNickAttributed(d[@"n"], (NSAttributedString *)base);
                }));
            }
        }
        // 4) 「进入房间」系统消息的专用入口：返回值里如果混着「我」就换掉
        for (NSString *sn in @[@"dealForEnterRoomMsg:",
                                @"dealForEnterRoomMsg_normal:",
                                @"dealForEnterRoomMsg_superChannel:"]) {
            SEL s = sel_registerName(sn.UTF8String);
            Method m = class_getInstanceMethod(hc, s);
            if (!m) continue;
            IMP orig = method_getImplementation(m);
            method_setImplementation(m, imp_implementationWithBlock(^id(id self_, id msg) {
                id base = ((id (*)(id, SEL, id))orig)(self_, s, msg);
                NSDictionary *d = TTVOursOf(msg);
                if (!d) return base;
                NSString *nick = d[@"n"];
                if (![nick isKindOfClass:[NSString class]] || !nick.length) return base;
                if ([base isKindOfClass:[NSAttributedString class]]) {
                    NSAttributedString *as = (NSAttributedString *)base;
                    NSString *txt = as.string;
                    if (!txt.length) return base;
                    // 把「我」换成目标昵称（只在这条我们自己插的消息上换）
                    NSMutableAttributedString *ms = [as mutableCopy];
                    NSRange r = [ms.string rangeOfString:@"我"];
                    while (r.location != NSNotFound) {
                        [ms replaceCharactersInRange:r withString:nick];
                        NSString *now = ms.string;
                        r = [now rangeOfString:@"我" options:0
                                         range:NSMakeRange(r.location + nick.length,
                                                           now.length - r.location - nick.length)];
                    }
                    return ms;
                }
                if ([base isKindOfClass:[NSString class]]) {
                    NSString *txt = (NSString *)base;
                    if ([txt rangeOfString:@"我"].location == NSNotFound) return base;
                    return [txt stringByReplacingOccurrencesOfString:@"我" withString:nick];
                }
                return base;
            }));
        }
        // 5) 正文里混了「我的昵称」（有些版本会把名字拼进正文），一并换掉
        for (NSString *sn in @[@"attributedSystemContent:", @"attributedMessageContent:"]) {
            SEL csel = sel_registerName(sn.UTF8String);
            Method cm = class_getInstanceMethod(hc, csel);
            if (!cm) continue;
            IMP corig = method_getImplementation(cm);
            method_setImplementation(cm, imp_implementationWithBlock(^id(id self_, id msg) {
                id base = ((id (*)(id, SEL, id))corig)(self_, csel, msg);
                NSDictionary *d = TTVOursOf(msg);
                if (!d) return base;
                NSString *nick = d[@"n"];
                if (![nick isKindOfClass:[NSString class]] || !nick.length) return base;
                if ([base isKindOfClass:[NSAttributedString class]]) {
                    NSAttributedString *as = (NSAttributedString *)base;
                    if (![as.string length]) return base;
                    NSMutableAttributedString *ms = [as mutableCopy];
                    // 「我」这个字是官方写死的；我的真实昵称也可能出现，两个都换
                    NSString *me = tt_myNick();
                    if (me.length) {
                        NSRange mr = [ms.string rangeOfString:me];
                        if (mr.location != NSNotFound)
                            [ms replaceCharactersInRange:mr withString:nick];
                    }
                    NSRange r = [ms.string rangeOfString:@"我"];
                    while (r.location != NSNotFound) {
                        [ms replaceCharactersInRange:r withString:nick];
                        NSString *now = ms.string;
                        r = [now rangeOfString:@"我" options:0
                                         range:NSMakeRange(r.location + nick.length,
                                                           now.length - r.location - nick.length)];
                    }
                    return ms;
                }
                return base;
            }));
        }
        TLog(ChStat, @"原生进房：昵称取名链路已接管");
    }

    // 公屏控件自己的 myuid：官方用它判断消息是不是「我自己」的。
    // 我们插进去的消息 uid 是目标观众，绝不能被当成自己。
    Class mctl = objc_getClass("RealTimeVoiceMessageControl");
    if (mctl) {
        SEL mys = sel_registerName("myuid");
        Method mym = class_getInstanceMethod(mctl, mys);
        if (mym) {
            IMP myorig = method_getImplementation(mym);
            method_setImplementation(mym, imp_implementationWithBlock(^unsigned int(id obj) {
                return ((unsigned int (*)(id, SEL))myorig)(obj, mys);
            }));
        }
    }

    Class micCls = objc_getClass("RealTimeMicControl");
    if (micCls) {
        SEL sel = sel_registerName("membersOnMic");
        Method m = class_getInstanceMethod(micCls, sel);
        if (m) {
            IMP orig = method_getImplementation(m);
            method_setImplementation(m, imp_implementationWithBlock(^id(id self_) {
                id arr = ((id (*)(id, SEL))orig)(self_, sel);
                gNatMicCtl = self_;
                return TTVInjectMembers([arr isKindOfClass:[NSArray class]] ? arr : nil);
            }));
            TLog(ChStat, @"原生进房：麦位接口已就位");
        }
    }
}

// 一个缓存观众「进房」：克隆官方样本消息 → 换成这个人的真实资料 → 投进官方公屏
static BOOL TTRoomNativeArrive(NSDictionary *d) {
    if (![d isKindOfClass:[NSDictionary class]]) return NO;
    NSString *nick = d[@"n"];
    if (![nick isKindOfClass:[NSString class]] || !nick.length) return NO;

    id tpl = gNatEnterTpl;
    id ctl = gNatMsgCtl;
    if (!tpl || !ctl) {
        if (!gNatLoggedNoTpl) {
            gNatLoggedNoTpl = YES;
            TLog(ChStat, @"原生进房：还没拿到官方「进入房间」样本。在房间里等真人进/出一次，或自己退出重进，就会抓到");
        }
        return NO;
    }

    id clone = TTVCloneObject(tpl);
    if (!clone) {
        TLog(ChStat, @"原生进房：这条消息造不出独立对象，跳过（不影响真人消息）");
        return NO;
    }

    uint64_t uid = [d[@"u"] unsignedLongLongValue];
    NSString *oldNick = nil;
    id origUser = TTVFindUserModel(tpl, 4);
    if (origUser) {
        @try { oldNick = [origUser valueForKey:@"nickName"]; } @catch (NSException *e) {}
        if (![oldNick isKindOfClass:[NSString class]] || !oldNick.length) {
            @try { oldNick = [origUser valueForKey:@"nick"]; } @catch (NSException *e) {}
        }
        id u2 = TTVCloneObject(origUser);
        if (u2 && u2 != origUser) {
            TTVReplaceIvarPointer(clone, origUser, u2);
            TTVSetUserFields(u2, d);
        }
    }

    // 先灌昵称/头像/uid，再把 uid 按值扫一遍（Swift 类没 ivar，KVC 有时也不认）
    TTVSetUserFields(clone, d);
    TTVTrySetFieldsOnMsg(clone, d);
    TTVPatchUidRaw(clone, tt_myUid(), uid);

    // 成品字符串里的旧昵称换成新昵称
    if ([oldNick isKindOfClass:[NSString class]] && oldNick.length &&
        ![oldNick isEqualToString:nick]) {
        TTVReplaceStringIn(clone, oldNick, nick, 4);
    }

    // 标记：之后官方拼昵称时会问我们「这条显示谁」
    TTVMarkOurs(clone, d);
    if (uid) {
        if (!gOursByUid) gOursByUid = [NSMutableDictionary dictionary];
        [gOursByUid removeObjectForKey:@(uid)];
        gOursByUid[@(uid)] = d;
    }

    @try {
        [(id<TTVMsgControlLike>)ctl addMsgToDealMessages:clone];
        return YES;
    } @catch (NSException *e) {
        TLog(ChCrash, @"原生进房投递失败：%@", e.reason);
        return NO;
    }
}

// 麦位上的人：官方要多少个就给多少个，多出来的用缓存观众补，头像昵称都是真人。
// 两道保险：① 满了 8 个就不动（TT 的房间最多 8 个麦位，多给会越界）；
//           ② 0.5 秒内重复调用直接复用上次的结果，别每次布局都克隆一遍对象。
static NSTimeInterval gInjectAt;
static NSArray *gInjectOut;
static BOOL gInjectLogged;

static NSArray *TTVInjectMembers(NSArray *orig) {
    if (![orig isKindOfClass:[NSArray class]]) return orig;
    if (!gArrived.count) return orig;
    if (orig.count == 0 || orig.count >= 8) return orig;

    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (gInjectOut && now - gInjectAt < 0.5) return gInjectOut;
    gInjectAt = now;

    id tmpl = orig.firstObject;
    if (!tmpl) return orig;

    NSMutableArray *out = [orig mutableCopy];
    NSUInteger want = MIN(gArrived.count, (NSUInteger)(8 - orig.count));
    for (NSUInteger i = 0; i < want; i++) {
        id u = TTVCloneObject(tmpl);
        if (!u) break;
        TTVSetUserFields(u, gArrived[i]);
        [out addObject:u];
        TTVKeep(u);
    }
    gInjectOut = out;
    if (!gInjectLogged) {
        gInjectLogged = YES;
        TLog(ChStat, @"原生进房：麦位已接管（原 %lu 人 + 本地 %lu 人）",
             (unsigned long)orig.count, (unsigned long)want);
    }
    return out;
}

static BOOL GuestArriveOne(void) {
    GuestCacheLoad();
    if (!gArrived) gArrived = [NSMutableArray array];
    if (!gPool) gPool = [NSMutableArray array];
    if (!gExpire) gExpire = [NSMutableDictionary dictionary];
    if (gGuestMap.count == 0) return NO;

    // 池子空了就重新洗一副牌，排除已经在房里的，保证同一轮不重复
    if (gPool.count == 0) {
        NSMutableArray *pool = [NSMutableArray array];
        for (NSDictionary *d in gGuestMap.allValues) {
            uint64_t uid = [d[@"u"] unsignedLongLongValue];
            BOOL inRoom = NO;
            for (NSDictionary *ad in gArrived) {
                if ([ad[@"u"] unsignedLongLongValue] == uid) { inRoom = YES; break; }
            }
            if (!inRoom) [pool addObject:d];
        }
        if (pool.count == 0) return NO;
        for (NSInteger i = (NSInteger)pool.count - 1; i > 0; i--) {
            NSUInteger j = arc4random_uniform((uint32_t)(i + 1));
            [pool exchangeObjectAtIndex:(NSUInteger)i withObjectAtIndex:j];
        }
        [gPool setArray:pool];
    }

    NSDictionary *d = gPool.firstObject;
    if (!d) return NO;
    [gPool removeObjectAtIndex:0];

    [gArrived insertObject:d atIndex:0];
    while ((NSInteger)gArrived.count > 60) [gArrived removeLastObject];

    uint64_t uid = [d[@"u"] unsignedLongLongValue];
    gExpire[@(uid)] = @(CFAbsoluteTimeGetCurrent() + (double)GuestStaySeconds());

    NSString *nick = d[@"n"];
    if (!nick.length) nick = @"游客";
    TLog(ChStat, @"本地进房：%@（房里 %lu 位，%ld 秒后退出）",
         nick, (unsigned long)gArrived.count, (long)GuestStaySeconds());

    // 只往官方公屏里投一条「XXX 进入房间」，不画任何自己的东西
    if (gGuestFeed) {
        @try { TTRoomNativeArrive(d); } @catch (NSException *e) {
            TLog(ChCrash, @"进房播报异常：%@", e.reason);
        }
    }
    return YES;
}

static void GuestTick(void) {
    if (!gGuestRunning || gGuestLeft <= 0) { gGuestRunning = NO; return; }
    if (!IsInVoiceRoom()) {                 // 人已经退出房间，别在后台继续演
        gGuestRunning = NO;
        gGuestLeft = 0;
        TLog(ChStat, @"已离开房间，本地进房自动停止");
        return;
    }
    @autoreleasepool {
        if (!GuestArriveOne()) { gGuestRunning = NO; gGuestLeft = 0; return; }
    }
    gGuestLeft--;
    if (!gGuestRunning || gGuestLeft <= 0) return;
    double gap = 1.2 + (double)arc4random_uniform(1200) / 1000.0;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(gap * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ GuestTick(); });
}

// ---------------------------------------------------------------- 是否在语音房里
// 「进房」必须发生在真实房间里才有意义 —— 否则进来的只是面板上的名单。
// CommonRealTimeVoiceRoomViewController 是 TT 的房间主 VC，子类/容器类都带 VoiceRoom。

static NSString *gGuestErr;

static BOOL TTVClassIsRoom(Class c) {
    if (!c) return NO;
    NSString *n = NSStringFromClass(c);
    if (!n.length) return NO;
    return ([n rangeOfString:@"VoiceRoom"].location != NSNotFound) ||
           ([n rangeOfString:@"LiveRoom"].location  != NSNotFound) ||
           ([n rangeOfString:@"RealTimeRoom"].location != NSNotFound);
}

static BOOL TTVVCIsRoom(UIViewController *vc, int depth) {
    if (!vc || depth > 8) return NO;
    if (TTVClassIsRoom([vc class])) return YES;
    for (UIViewController *ch in vc.childViewControllers) {
        if (TTVVCIsRoom(ch, depth + 1)) return YES;
    }
    if (vc.presentedViewController && TTVVCIsRoom(vc.presentedViewController, depth + 1)) {
        return YES;
    }
    return NO;
}

static BOOL IsInVoiceRoom(void) {
    @try {
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            if (w.hidden) continue;
            if (w.windowLevel > UIWindowLevelAlert) continue;   // 跳过我们自己的面板窗口
            if (TTVVCIsRoom(w.rootViewController, 0)) return YES;
        }
    } @catch (NSException *e) {}
    return NO;
}

static NSString *GuestLastError(void) { return gGuestErr; }

static BOOL GuestStart(NSInteger n) {
    GuestCacheLoad();
    gGuestErr = nil;
    if (gGuestMap.count == 0) {
        gGuestErr = @"缓存里还没有人 —— 先去广场点开几个别人的主页";
        return NO;
    }
    if (!IsInVoiceRoom()) {
        gGuestErr = @"当前不在语音房间里 —— 先进一个房间，再回来点开始";
        TLog(ChStat, @"本地进房被拦下：不在房间内");
        return NO;
    }
    if (n <= 0) n = GuestTargetCount();
    GuestSetTarget(n);
    if (!gArrived) gArrived = [NSMutableArray array];
    [gPool removeAllObjects];          // 新一轮重新洗牌
    gGuestRunning = YES;
    gGuestLeft = n;
    TLog(ChStat, @"本地进房开始：目标 %ld 人 · 缓存 %lu 位 · 停留 %ld 秒",
         (long)n, (unsigned long)gGuestMap.count, (long)GuestStaySeconds());
    GuestTick();
    return YES;
}

static void GuestStop(void) {
    if (!gGuestRunning) return;
    gGuestRunning = NO;
    gGuestLeft = 0;
    TLog(ChStat, @"本地进房已停止");
}

// ---------------------------------------------------------------- 本地麦位状态

static NSMutableDictionary<NSNumber *, NSMutableDictionary *> *gSeat;

static NSMutableDictionary *SeatOf(uint64_t uid) {
    if (!gSeat) gSeat = [NSMutableDictionary dictionary];
    NSNumber *k = @(uid);
    NSMutableDictionary *d = gSeat[k];
    if (!d) {
        d = [@{ @"mic": @NO, @"adm": @NO, @"mute": @NO } mutableCopy];
        gSeat[k] = d;
    }
    return d;
}

static NSInteger SeatMicCount(void) {
    NSInteger n = 0;
    for (NSMutableDictionary *d in gSeat.allValues) if ([d[@"mic"] boolValue]) n++;
    return n;
}

// ---------------------------------------------------------------- 开屏：真·跳过

static NSMutableSet *gSplashNotified;   // 已经替它回调过失败的广告对象

static void InstallSplashKill(void) {
    NSUInteger n = 0;
    if (!gSplashNotified) gSplashNotified = [NSMutableSet set];

    // 1) TT 自己的开屏工具
    //
    // v25 之前是直接把 createSplashAdViewAndLoadAdData 吞掉，
    // 结果 TT 永远等不到「加载完成/失败」的回调，启动流程卡住。
    // 现在：让 TT 自己的流程正常走完（它内部会调 CSJ 的 loadAdData，
    // 而 CSJ 的展示入口已经被掐掉、超时压到 0.2 秒），
    // 只把它的**展示**动作掐掉。这样 TT 的状态机完整，不会卡。
    for (NSString *cn in @[@"TTDSPSplashTool", @"TTIOPSplashTool"]) {
        Class c = objc_getClass(cn.UTF8String);
        if (!c) continue;
        // 展示类动作：不执行
        for (NSString *sn in @[@"onSplashAdSuccessToPresentWithAd:",
                                @"onSplashAdSuccessPresentScreenWithAd:",
                                @"onSplashAdFailToPresentWithAd:error:"]) {
            SEL ps = sel_registerName(sn.UTF8String);
            Method pm = class_getInstanceMethod(c, ps);
            if (!pm) continue;
            method_setImplementation(pm, imp_implementationWithBlock(^(id obj, id a, id b) {
                (void)obj; (void)a; (void)b;
            }));
            n++;
        }
        // 关闭动作：执行（把广告窗口收掉，避免残留）
        SEL cs = sel_registerName("closeAndFreeSplashAd");
        Method cm = class_getInstanceMethod(c, cs);
        if (cm) {
            IMP corig = method_getImplementation(cm);
            method_setImplementation(cm, imp_implementationWithBlock(^(id obj) {
                @try { ((void (*)(id, SEL))corig)(obj, cs); } @catch (NSException *e) {}
            }));
            n++;
        }
    }

    // 2) 穿山甲 CSJ
    //
    // v25 之前是直接把 loadAdData 吞掉 —— 结果 SDK 的状态机永远走不到
    // 「加载失败」那个分支，TT 那边一直在等广告回调，表现为
    // 「点开屏同意后卡住，等好几秒才进去」。
    // 现在改成：loadAdData 照常调用（让它按正常流程走完），
    // 但把容忍超时压到 0.2 秒，同时把**展示**入口掐掉 ——
    // 广告照样加载、照样回调，TT 不再等，只是不会真的显示出来。
    Class csj = objc_getClass("CSJSplashAd");
    if (csj) {
        // 展示入口：不显示
        for (NSString *sn in @[@"showSplashViewInRootViewController:",
                                @"p_showSplashViewInRootViewController:",
                                @"showSplashCardInRootVC:"]) {
            SEL ss = sel_registerName(sn.UTF8String);
            Method sm = class_getInstanceMethod(csj, ss);
            if (!sm) continue;
            method_setImplementation(sm, imp_implementationWithBlock(^(id obj, id a) { (void)obj; (void)a; }));
            n++;
        }

        // v25：这里原来是把 setter 整个吞掉 —— 结果 SDK 自己的 ivar 还是默认 5 秒，
        // 我们只骗过了 getter，超时照样等满 5 秒。现在改成「调用原实现，但把值压到 0.2」。
        SEL ts = sel_registerName("setTolerateTimeout:");
        Method tm = class_getInstanceMethod(csj, ts);
        if (tm) {
            IMP torig = method_getImplementation(tm);
            method_setImplementation(tm, imp_implementationWithBlock(^(id obj, double v) {
                (void)v;
                ((void (*)(id, SEL, double))torig)(obj, ts, 0.2);
            }));
            n++;
        }

        SEL gs = sel_registerName("tolerateTimeout");
        Method gm = class_getInstanceMethod(csj, gs);
        if (gm) { method_setImplementation(gm, imp_implementationWithBlock(^double(id obj) {
            (void)obj; return 0.2;
        })); n++; }

        // 兜底：0.4 秒后如果 SDK 还没回调失败，我们替它回调一次。
        // TT 的开屏工具靠这个回调把流程放行，不回调就会卡在启动阶段。
        SEL dl = sel_registerName("delegate");
        Method dm = class_getInstanceMethod(csj, dl);
        if (dm) {
            IMP dorig = method_getImplementation(dm);
            method_setImplementation(dm, imp_implementationWithBlock(^id(id obj) {
                id del = ((id (*)(id, SEL))dorig)(obj, dl);
                if (del && ![gSplashNotified containsObject:obj]) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{
                        @try {
                            if ([gSplashNotified containsObject:obj]) return;
                            [gSplashNotified addObject:obj];
                            // CSJSplashAd 的委托回调名就是这一个
                            for (NSString *fn in @[@"splashAdDidFailToLoadWithError:",
                                                   @"splash:didFailToLoadAdWithError:",
                                                   @"onSplashAdLoadFailWithAd:error:"]) {
                                SEL fs = sel_registerName(fn.UTF8String);
                                if (![del respondsToSelector:fs]) continue;
                                NSError *err = [NSError errorWithDomain:@"ttvc" code:-1 userInfo:nil];
                                @try {
                                    if ([fn hasPrefix:@"splashAdDidFail"]) {
                                        ((void (*)(id, SEL, id))objc_msgSend)(del, fs, err);
                                    } else if ([fn hasPrefix:@"splash:"]) {
                                        ((void (*)(id, SEL, id, id))objc_msgSend)(del, fs, obj, err);
                                    } else {
                                        ((void (*)(id, SEL, id, id))objc_msgSend)(del, fs, obj, err);
                                    }
                                } @catch (NSException *e) {}
                                break;
                            }
                        } @catch (NSException *e) {}
                    });
                }
                return del;
            }));
            n++;
        }
    }

    // 3) 其他家的开屏：load 一律不执行
    NSArray *others = @[@"BUSplashAd", @"XAdSplashAd", @"XAdCustomSplashAd",
                        @"BaiduMobAdSplash", @"FTAdSplashViewController"];
    for (NSString *cn in others) {
        Class c = objc_getClass(cn.UTF8String);
        if (!c) continue;
        unsigned int mc = 0;
        Method *ms = class_copyMethodList(c, &mc);
        if (!ms) continue;
        for (unsigned int i = 0; i < mc; i++) {
            const char *sn = sel_getName(method_getName(ms[i]));
            if (strncasecmp(sn, "load", 4) != 0) continue;
            // 只替换返回 void 的：返回 BOOL / 对象的方法被换成空实现，
            // 调用方会读到垃圾返回值，反而更容易崩。
            const char *enc = method_getTypeEncoding(ms[i]);
            if (!enc || enc[0] != 'v') continue;
            method_setImplementation(ms[i], imp_implementationWithBlock(^(id obj) { (void)obj; }));
            n++;
        }
        free(ms);
    }

    // 4) 倒计时模型归零
    Class iop = objc_getClass("TTSplashScreenIOPModel");
    if (iop) {
        // v25：countDownTime 的返回类型是「对象」（NSString），原来写 ^NSInteger 返回 0，
        // 调用方会把 0 当对象指针用 —— 拿到的倒计时是个垃圾值，开屏就会卡在那儿等。
        SEL s = sel_registerName("countDownTime");
        Method m = class_getInstanceMethod(iop, s);
        if (m) { method_setImplementation(m, imp_implementationWithBlock(^id(id obj) {
            (void)obj; return @"";
        })); n++; }
    }

    gHookOK += n;
    TLog(ChSplash, @"开屏跳过：已接管 %lu 个加载入口（不再等 5 秒超时）", (unsigned long)n);
}

// ---------------------------------------------------------------- 窗口级长按
//
// 旧做法是把 UILongPressGestureRecognizer 挂到 key window 上。问题：
//   1. App 换窗口（广场 / 房间 / 直播）后，旧的留在旧窗口，新窗口上没有；
//   2. 多个窗口都挂过时，一次长按触发多次 ShowPanel；
//   3. 房间里有自己的手势在抢，表现就是「一闪就没了，然后卡住」。
// 现在改成拦 -[UIWindow sendEvent:]，自己数时间，完全不动 TT 的手势链。

static void (*gOrigWinSendEvent)(id, SEL, UIEvent *);
static IMP  gOurWinImp;
static uint64_t gPressGen;
static CGPoint  gPressStart;
static BOOL     gPressLive;

static void TTVWindowSendEvent(id win, SEL cmd, UIEvent *ev) {
    // 防自递归：万一被装了两次，gOrigWinSendEvent 会指向我们自己 → 无限递归直接崩。
    // 这里用线程局部深度兜底，并且只在原始实现不是自己时才转交，绝不递归回自己。
    static __thread int depth = 0;
    if (depth > 2) {
        if (gOrigWinSendEvent && (IMP)gOrigWinSendEvent != gOurWinImp)
            gOrigWinSendEvent(win, cmd, ev);
        return;
    }
    depth++;
    @try {
        // 只在「面板没开 + 单指触摸事件」时计时，其余事件（按键、遥控、多指）直接放过
        BOOL ours = (gPanelWin && win == (id)gPanelWin);
        if (!ours && ev && ev.type == UIEventTypeTouches && ev.allTouches.count == 1) {
            UITouch *t = ev.allTouches.anyObject;
            if (t) {
                UITouchPhase ph = t.phase;
                if (ph == UITouchPhaseBegan) {
                    gPressStart = [t locationInView:nil];
                    gPressLive = YES;
                    uint64_t gen = ++gPressGen;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.75 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{
                        if (gen == gPressGen && gPressLive && !gPanelWin && !gPanelOpening) {
                            gPressLive = NO;
                            // 再让一拍：绝不在事件派发栈里建窗口
                            dispatch_async(dispatch_get_main_queue(), ^{ ShowPanel(); });
                        }
                    });
                } else if (ph == UITouchPhaseMoved) {
                    CGPoint p = [t locationInView:nil];
                    if (fabs(p.x - gPressStart.x) > 16 || fabs(p.y - gPressStart.y) > 16) {
                        gPressLive = NO;
                        gPressGen++;
                    }
                } else if (ph == UITouchPhaseEnded || ph == UITouchPhaseCancelled) {
                    gPressLive = NO;
                    gPressGen++;
                }
            }
        }
    } @catch (NSException *e) {}
    if (gOrigWinSendEvent) gOrigWinSendEvent(win, cmd, ev);
    depth--;
}

static void InstallWindowLongPress(void) {
    // 幂等：装过就不再装。装两次会让原始实现指向自己，触摸进来就是无限递归。
    static BOOL done = NO;
    if (done) return;
    Class c = objc_getClass("UIWindow");
    if (!c) { gHookMiss++; return; }
    SEL s = sel_registerName("sendEvent:");
    Method m = class_getInstanceMethod(c, s);
    if (!m) { gHookMiss++; return; }
    IMP ours = imp_implementationWithBlock(^(id win, UIEvent *ev) {
        TTVWindowSendEvent(win, s, ev);
    });
    gOrigWinSendEvent = (void (*)(id, SEL, UIEvent *))method_getImplementation(m);
    gOurWinImp = ours;
    method_setImplementation(m, ours);
    done = YES;
    gHookOK++;
    TLog(ChCore, @"长按改走窗口事件层（不再挂手势识别器）");
}

// ---------------------------------------------------------------- 给面板用的封装
// 面板代码在文件前部，只能看到这些函数的声明，不能碰上面的 static 变量。

static NSInteger WalletCoins(void)   { return gCoins; }
static NSInteger WalletDiamond(void) { return gDiamond; }

static void WalletSetCoins(NSInteger v) {
    gCoins = MAX((NSInteger)0, v);
    WalletSave();
}

static void WalletSetDiamond(NSInteger v) {
    gDiamond = MAX((NSInteger)0, v);
    WalletSave();
}

static void WalletTopUp(void) {
    gCoins   += 10000;
    gDiamond += 1000;
    WalletSave();
    TLog(ChLook, @"本地充值：T豆 +10000 / 红钻 +1000（仅本机）");
}

static void WalletClearAll(void) {
    gCoins = 0;
    gDiamond = 0;
    WalletSave();
    TLog(ChLook, @"本地余额已清零");
}

static NSInteger WalletGuestCacheCount(void) {
    GuestCacheLoad();
    return (NSInteger)gGuestMap.count;
}

static NSString *WalletGuestStat(void) {
    GuestCacheLoad();
    return [NSString stringWithFormat:@"已缓存 %lu 位真实用户 · 本轮已进房 %lu 位%@",
            (unsigned long)gGuestMap.count, (unsigned long)gArrived.count,
            gGuestRunning ? @" · 进房中" : @""];
}

static BOOL WalletStartGuests(NSInteger n) { return GuestStart(n); }
static void WalletStopGuests(void)         { GuestStop(); }

static void WalletClearGuests(void) {
    [gArrived removeAllObjects];
    [gSeat removeAllObjects];
    GuestStop();
}

static BOOL WalletBuyRank(NSInteger lv) { return RankBuy(lv); }
static BOOL WalletBuyMystery(NSInteger days, NSInteger cost) { return MysteryBuy(days, cost); }

static NSString *WalletGiftName(void) {
    int i = (int)gWalletGiftIdx;
    if (i < 0 || i >= kGiftCount) i = 0;
    return [NSString stringWithUTF8String:kGifts[i].name];
}

static NSInteger WalletGiftPrice(void) {
    int i = (int)gWalletGiftIdx;
    if (i < 0 || i >= kGiftCount) i = 0;
    return kGifts[i].price;
}

static BOOL WalletSendGift(int idx, NSInteger count) {
    if (idx < 0 || idx >= kGiftCount) return NO;
    if (count < 1) count = 1;
    NSInteger total = kGifts[idx].price * count;
    if (!WalletSpendCoins(total)) return NO;
    NSString *who = gArrived.count ? gArrived[0][@"n"] : @"我";
    @try { [[TTGiftFx shared] playGiftIndex:idx count:count sender:who]; }
    @catch (NSException *e) {}
    TLog(ChStat, @"本地送礼：%@ ×%ld · 花费 %@ · 余额 %@",
         [NSString stringWithUTF8String:kGifts[idx].name], (long)count,
         FmtNum(total), FmtNum(gCoins));
    return YES;
}

static NSString *WalletRankLine(void) {
    if (gLookNoble <= 0) return @"当前：暂未成为贵族";
    return [NSString stringWithFormat:@"当前：%@ · 贵族值 %@ · 剩余 %ld 天",
            LookNobleTitle(gLookNoble), FmtNum(gLookNobleValue), (long)gLookNobleDays];
}

static NSString *WalletMysteryLine(void) {
    if (!gLookMystery) return @"当前：未开通神秘人";
    return [NSString stringWithFormat:@"当前：神秘人 Lv%ld · 剩余 %ld 天",
            (long)gLookMysteryLevel, (long)gLookNobleDays];
}

static void WalletResetNobleValue(void) {
    gLookNobleValue = 0;
    LookSetInt(@"ttvc_look_noble_value", 0);
    LookLoad();
    TLog(ChLook, @"贵族值已重设为 0");
}

static void WalletResetNobleDays(NSInteger d) {
    gLookNobleDays = d;
    LookSetInt(@"ttvc_look_noble_days", d);
    LookLoad();
    TLog(ChLook, @"贵族剩余天数已设为 %ld", (long)d);
}

static NSInteger WalletRankPrice(NSInteger lv) {
    if (lv <= 0 || lv >= 9) return 0;
    return kRankPrice[lv];
}

static int WalletGiftCount(void) { return kGiftCount; }

static UIImage *WalletGiftIcon(NSInteger idx) { return GiftIcon((int)idx); }

static NSString *WalletGiftNameOf(int idx) {
    if (idx < 0 || idx >= kGiftCount) return @"?";
    return [NSString stringWithUTF8String:kGifts[idx].name];
}

static NSInteger WalletGiftPriceOf(int idx) {
    if (idx < 0 || idx >= kGiftCount) return 0;
    return kGifts[idx].price;
}

static NSString *WalletGiftTitle(int idx) {
    if (idx < 0 || idx >= kGiftCount) return @"";
    NSString *nm = [NSString stringWithUTF8String:kGifts[idx].name];
    NSString *ds = [NSString stringWithUTF8String:kGifts[idx].desc];
    return [NSString stringWithFormat:@"%@    %@ T豆", nm, FmtNum(kGifts[idx].price)];
}

static void WalletClearCache(void) {
    [gGuestMap removeAllObjects];
    [gArrived removeAllObjects];
    [gSeat removeAllObjects];
    GuestStop();
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u removeObjectForKey:V18_GUEST_KEY];
    [u removeObjectForKey:V25_COPY_KEY];
    [u synchronize];
    TLog(ChStat, @"进房名单已清空");
}

static void WalletMysteryOff(void) {
    gLookMystery = NO;
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u setBool:NO forKey:@"ttvc_look_mystery"];
    [u synchronize];
    LookLoad();
    ApplyLookVisible();
    TLog(ChLook, @"神秘人身份已关闭（本机）");
}

#pragma mark - 入口

static const NSInteger kBuildNo = 32;


#pragma mark - v20 主页数字直写 / 侧边栏入口

// TT 的「我的」页面是 SwiftUI 画的，数字位都会带 accessibilityIdentifier
// （常量来自 TTSCHomeMyProfileIds：idCoinBalanceText / idDiamondBalanceText / idUserId …）。
// 这里每 0.4 秒扫一次视图树，按 identifier 把文本直接写进去：
//   * 钱包的 T豆 / 红钻 —— 改完立刻在我的页顶部看到
//   * 自定义 ID        —— 不管伪装总开关开没开，只要填了 ID 就显示
// 侧边栏「TT 插件」入口也用同一次扫描定位「TT活动」那一行，放在它正下方。

@interface TTVTapTarget : NSObject
@property (nonatomic, copy) void (^onTap)(void);
- (void)tap:(id)sender;
@end

@implementation TTVTapTarget
- (void)tap:(id)sender { if (self.onTap) self.onTap(); }
@end

static NSString *TTIdConst(NSString *cls, NSString *selName) {
    Class c = NSClassFromString(cls);
    if (!c) return nil;
    SEL sel = NSSelectorFromString(selName);
    if (![c respondsToSelector:sel]) return nil;
    id v = nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    @try { v = [c performSelector:sel]; } @catch (NSException *e) { v = nil; }
#pragma clang diagnostic pop
    return [v isKindOfClass:[NSString class]] ? v : nil;
}

// 往控件里写文本。分三种情况：
//   1) 本来就是 UILabel / YYLabel → 直接改 text
//   2) 是组合视图（SwiftUI 宿主 / 容器） → 往下找 UILabel 改它
//   3) 找不到任何可写文本 → 在上面盖一个同尺寸的透明底 UILabel，保证数字一定看得见
static UILabel *TTVFindLabel(UIView *v, int depth) {
    if (!v || depth < 0) return nil;
    if ([v isKindOfClass:[UILabel class]]) return (UILabel *)v;
    for (UIView *sub in v.subviews) {
        UILabel *l = TTVFindLabel(sub, depth - 1);
        if (l) return l;
    }
    return nil;
}

static void TTVForceText(UIView *v, NSString *t) {
    if (!v || !t.length) return;
    static __thread int depth = 0;
    if (depth > 3) return;
    depth++;
    @try {
        UILabel *l = nil;
        if ([v isKindOfClass:[UILabel class]]) l = (UILabel *)v;
        else l = TTVFindLabel(v, 4);

        if (l) {
            NSString *want = TTVKeepAffix(l.text, t);
            if (![l.text isEqualToString:want]) l.text = want;
            depth--;
            return;
        }

        // 没有可写文本：自己贴一个
        UILabel *ov = (UILabel *)[v viewWithTag:0x7A11];
        if (![ov isKindOfClass:[UILabel class]]) {
            ov = [UILabel new];
            ov.tag = 0x7A11;
            ov.backgroundColor = [UIColor clearColor];
            ov.textAlignment = NSTextAlignmentCenter;
            ov.font = [UIFont systemFontOfSize:MAX(9.0, MIN(15.0, v.bounds.size.height * 0.62))
                                        weight:UIFontWeightSemibold];
            ov.textColor = [UIColor whiteColor];
            ov.userInteractionEnabled = NO;
            ov.frame = v.bounds;
            ov.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [v addSubview:ov];
        }
        if (![ov.text isEqualToString:t]) ov.text = t;
    } @catch (NSException *e) {
    } @finally {
        depth--;
    }
}

static NSString *gAvatarIdent;
static UIView   *gAvatarFoundView;

static UIButton *gSideBtn;
static __weak UIView *gSideAnchor;
static NSString *gSideIdent;
static NSString *gSideLabelIdent;
static BOOL gSideFound;
static NSUInteger gProfileHits;

static NSUInteger gIdentLogHits;

static void TTVScanProfile(UIView *v, int *budget) {
    if (!v || *budget <= 0) return;
    (*budget)--;
    NSString *ident = nil;
    @try { ident = v.accessibilityIdentifier; } @catch (NSException *e) { ident = nil; }
    if (ident.length) {
        NSString *l = TTVNorm(ident);
        BOOL minePage = TTVIsSelfView(v);
        if ([l containsString:@"coinbalance"] || [gWalletCoinIds containsObject:l]) {
            TTVForceText(v, FmtNum(WalletCoins()));
        } else if ([l containsString:@"diamondbalance"] || [gWalletDiamondIds containsObject:l]) {
            TTVForceText(v, FmtNum(WalletDiamond()));
        } else if (gFakeID.length && ([l containsString:@"userid"] || [l containsString:@"ttid"] ||
                   ([l containsString:@"account"] && ![l containsString:@"coin"]))) {
            TTVForceText(v, gFakeID);
        } else if (minePage && gFeat[FeatProfileFake] &&
                   ([l containsString:@"visitorscount"] || [l containsString:@"visitorstotal"] ||
                    [l containsString:@"visitorcardtotal"] || [l containsString:@"visitcount"] ||
                    [l containsString:@"visitedcount"] || [l containsString:@"visitor"])) {
            if (gFakeVisitors >= 0) {
                TTVForceText(v, [NSString stringWithFormat:@"%ld", (long)gFakeVisitors]);
            }
        }
        if (gIdentLogHits < 12 && ([l containsString:@"visitor"] || [l containsString:@"coinbalanc"] ||
                                   [l containsString:@"diamondbalanc"] || [l containsString:@"userid"])) {
            gIdentLogHits++;
            TLog(ChProfile, @"命中控件 %@（%@，可写文本=%@）", ident,
                 NSStringFromClass([v class]),
                 TTVFindLabel(v, 4) ? @"有" : @"无");
        }
        if (gAvatarIdent && [ident isEqualToString:gAvatarIdent]) {
            gAvatarFoundView = v;
        }
        if (gSideIdent && [ident isEqualToString:gSideIdent]) {
            gSideAnchor = v;
            gSideFound = YES;
        } else if (!gSideFound && gSideLabelIdent && [ident isEqualToString:gSideLabelIdent]) {
            gSideAnchor = v;
            gSideFound = YES;
        }
    }
    NSArray *subs = v.subviews;
    for (NSUInteger i = 0; i < subs.count; i++) TTVScanProfile(subs[i], budget);
}

// 头像旁的会员 / 贵族标识：用 TT 包内的官方图（不是自绘），位置比着头像右下角贴。
// 默认关闭，外观页有开关；开着且 TT 自己没画的时候才补，重复也会被 ticker 收敛成一份。
static BOOL gAvatarBadgeOn;
static NSString *gAvatarIdent;
static UIView *gAvatarFoundView;
static UIImageView *gAvMemberView;
static UIImageView *gAvNobleView;

static void TTVUpdateAvatarBadge(UIView *avatar) {
    if (!avatar || !avatar.superview) {
        gAvMemberView.hidden = YES;
        gAvNobleView.hidden = YES;
        return;
    }
    UIImage *mi = LookMemberImage();
    UIImage *ni = LookNobleImage();

    if (!gAvMemberView) {
        gAvMemberView = [[UIImageView alloc] initWithFrame:CGRectZero];
        gAvMemberView.contentMode = UIViewContentModeScaleAspectFit;
    }
    if (!gAvNobleView) {
        gAvNobleView = [[UIImageView alloc] initWithFrame:CGRectZero];
        gAvNobleView.contentMode = UIViewContentModeScaleAspectFit;
    }

    UIView *host = avatar.superview;
    CGRect ar = avatar.frame;
    CGFloat x = CGRectGetMaxX(ar) - 4;
    CGFloat y = CGRectGetMaxY(ar) - 20;
    CGFloat h = 17;

    gAvNobleView.image = ni;
    gAvNobleView.hidden = (ni == nil);
    if (ni) {
        CGFloat w = h * (ni.size.width > 0 ? ni.size.width / ni.size.height : 3.0);
        w = MIN(MAX(w, 20), 68);
        gAvNobleView.frame = CGRectMake(x - w, y, w, h);
        x -= (w + 3);
        if (gAvNobleView.superview != host) {
            [gAvNobleView removeFromSuperview];
            [host addSubview:gAvNobleView];
        }
        [host bringSubviewToFront:gAvNobleView];
    }
    gAvMemberView.image = mi;
    gAvMemberView.hidden = (mi == nil);
    if (mi) {
        CGFloat w = h * (mi.size.width > 0 ? mi.size.width / mi.size.height : 2.4);
        w = MIN(MAX(w, 26), 74);
        gAvMemberView.frame = CGRectMake(x - w, y, w, h);
        if (gAvMemberView.superview != host) {
            [gAvMemberView removeFromSuperview];
            [host addSubview:gAvMemberView];
        }
        [host bringSubviewToFront:gAvMemberView];
    }
}

static void TTVInstallSideEntry(void) {
    gAvatarIdent    = TTIdConst(@"TTSCHomeMyProfileIds", @"idAvatar");
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    // 第一次安装默认开着：头像旁的会员 / 贵族官方标识直接可见，不想要可以关。
    gAvatarBadgeOn  = ([ud objectForKey:@"ttvc_look_avbadge"] == nil)
                      ? YES : [ud boolForKey:@"ttvc_look_avbadge"];
    gSideIdent      = TTIdConst(@"TTSCHomeMySidebarIds", @"idActivityCenterEntry");
    gSideLabelIdent = TTIdConst(@"TTSCHomeMySidebarIds", @"idActivityCenterLabel");
    if (!gSideIdent && !gSideLabelIdent) {
        TLog(ChCore, @"侧边栏 ID 常量没取到，TT插件入口只能用长按");
        return;
    }
    TLog(ChCore, @"侧边栏锚点：%@ / %@ · 头像锚点：%@",
         gSideIdent ?: @"-", gSideLabelIdent ?: @"-", gAvatarIdent ?: @"-");

    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.backgroundColor = [UIColor colorWithWhite:1 alpha:0.10];
    b.layer.cornerRadius = 10;
    b.layer.cornerCurve = kCACornerCurveContinuous;
    b.layer.borderWidth = 1.0 / [UIScreen mainScreen].scale;
    b.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.20].CGColor;
    [b setTitle:@"   TT 插件" forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:15.5 weight:UIFontWeightSemibold];
    b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    b.contentEdgeInsets = UIEdgeInsetsMake(0, 46, 0, 12);
    if (@available(iOS 13.0, *)) {
        UIImage *ic = [UIImage systemImageNamed:@"wrench.and.screwdriver.fill"];
        [b setImage:ic forState:UIControlStateNormal];
        b.tintColor = [UIColor whiteColor];
        b.imageEdgeInsets = UIEdgeInsetsMake(0, 16, 0, 0);
    }
    b.hidden = YES;

    TTVTapTarget *tg = [TTVTapTarget new];
    tg.onTap = ^{ ShowPanel(); };
    [b addTarget:tg action:@selector(tap:) forControlEvents:UIControlEventTouchUpInside];
    objc_setAssociatedObject(b, "ttv_tap_target", tg, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    gSideBtn = b;
}

// ---------------------------------------------------------------- v25 房间成员条头像（圈1）
//
// 圈1 那条横栏（左边一个头像，右边「N人 / 下麦」「N只 / 在房」）是官方控件。
// 这里不再往窗口上铺浮层，只在那条横栏**内部**贴一排真实头像：
// 它是横栏的子视图，跟着横栏一起移动、一起被裁剪，看起来就是横栏自己的一部分。

static NSCache *gAvaCache;

static void TTVAvatarLoad(NSString *u, UIImageView *iv) {
    if (![u isKindOfClass:[NSString class]] || u.length < 8 || !iv) return;
    if (!gAvaCache) {
        gAvaCache = [NSCache new];
        gAvaCache.countLimit = 160;
    }
    UIImage *hit = [gAvaCache objectForKey:u];
    if (hit) { iv.image = hit; return; }
    iv.image = nil;
    NSURL *url = [NSURL URLWithString:u];
    if (!url) return;
    __weak UIImageView *wiv = iv;
    NSURLSessionDataTask *t = [[NSURLSession sharedSession]
        dataTaskWithURL:url
      completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        if (!d.length) return;
        UIImage *img = [UIImage imageWithData:d];
        if (!img) return;
        [gAvaCache setObject:img forKey:u];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (wiv) wiv.image = img;
        });
    }];
    [t resume];
}

@interface TTAvatarStrip : UIView
@property (nonatomic, copy) NSArray *items;
@end

@implementation TTAvatarStrip {
    NSMutableArray<UIImageView *> *_ivs;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = [UIColor clearColor];
    self.userInteractionEnabled = NO;
    self.clipsToBounds = YES;
    _ivs = [NSMutableArray array];
    return self;
}

- (void)setItems:(NSArray *)items {
    _items = [items copy];
    NSUInteger need = MIN(_items.count, (NSUInteger)12);
    while (_ivs.count > need) {
        UIImageView *v = _ivs.lastObject;
        [_ivs removeLastObject];
        [v removeFromSuperview];
    }
    while (_ivs.count < need) {
        UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectZero];
        iv.contentMode = UIViewContentModeScaleAspectFill;
        iv.clipsToBounds = YES;
        iv.layer.cornerRadius = 12;
        iv.layer.cornerCurve = kCACornerCurveContinuous;
        iv.layer.borderWidth = 1.0;
        iv.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.55].CGColor;
        iv.backgroundColor = [UIColor colorWithWhite:1 alpha:0.22];
        [self addSubview:iv];
        [_ivs addObject:iv];
    }
    [self layoutItems];
}

- (void)layoutItems {
    CGFloat size = MIN(24.0, MAX(16.0, self.bounds.size.height - 8));
    CGFloat gap = 3.0, x = 0;
    for (NSUInteger i = 0; i < _ivs.count; i++) {
        UIImageView *iv = _ivs[i];
        iv.layer.cornerRadius = size / 2.0;
        iv.frame = CGRectMake(x, (self.bounds.size.height - size) / 2.0, size, size);
        x += size + gap;
        NSDictionary *d = (i < _items.count) ? _items[i] : nil;
        NSString *u = d[@"a"];
        if ([u isKindOfClass:[NSString class]] && u.length > 8) {
            TTVAvatarLoad(u, iv);
        } else {
            iv.image = nil;
        }
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self layoutItems];
}

@end

static TTAvatarStrip *gStrip;

// 从视图树里认出圈1 那条横条（写着「1人 / 下麦」「1只 / 在房」的那一栏）。
//
// 之前用「向上找宽度>半屏的容器」定位，结果抓到的是外层大容器，
// 头像被贴到看不见的地方 —— 这就是圈1 没有头像的原因。
// 这次改成：先找到写着「下麦」或「在房」的标签，
// 再找**同时包含这些标签**的那个最近的公共父视图 —— 那才是这条横条本身。
static UIView *TTVFindMemberBarIn(UIView *root, UIWindow *kw, int depth) {
    if (!root || depth > 26) return nil;
    if ([root isKindOfClass:[TTAvatarStrip class]]) return nil;
    NSString *cn = NSStringFromClass([root class]);
    if ([cn containsString:@"TTSPanel"]) return nil;

    // 收集这一层里的「下麦 / 在房」标签
    NSMutableArray<UILabel *> *marks = [NSMutableArray array];
    for (UIView *sub in root.subviews) {
        if (![sub isKindOfClass:[UILabel class]] || sub.hidden) continue;
        NSString *t = ((UILabel *)sub).text;
        if (![t isKindOfClass:[NSString class]] || !t.length) continue;
        if ([t containsString:@"下麦"] || [t containsString:@"在房"]) [marks addObject:(UILabel *)sub];
    }
    if (marks.count) {
        // 公共祖先：从第 0 个标签往上走，每步检查是不是也包含其它标签
        UIView *p = marks.firstObject.superview;
        for (int i = 0; i < 5 && p; i++) {
            NSUInteger inside = 0;
            for (UILabel *m in marks) {
                if (m == p || [m isDescendantOfView:p]) inside++;
            }
            if (inside == marks.count) {
                CGRect r = CGRectZero;
                @try { r = [p convertRect:p.bounds toView:kw]; } @catch (NSException *e) { break; }
                // 这条横条：横向铺开、不高、位置在房间中段
                if (r.size.width > 120 && r.size.width <= kw.bounds.size.width - 4 &&
                    r.size.height >= 18 && r.size.height <= 120 &&
                    r.origin.y > kw.bounds.size.height * 0.30 &&
                    r.origin.y < kw.bounds.size.height * 0.80) {
                    return p;
                }
            }
            p = p.superview;
        }
    }

    for (UIView *sub in root.subviews) {
        UIView *r = TTVFindMemberBarIn(sub, kw, depth + 1);
        if (r) return r;
    }
    return nil;
}

static void TTVSyncMemberBar(void) {
    if (!IsInVoiceRoom() || gArrived.count == 0) {
        if (gStrip) { [gStrip removeFromSuperview]; gStrip = nil; }
        return;
    }
    UIWindow *kw = KeyWin();
    if (!kw) return;
    UIView *bar = TTVFindMemberBarIn(kw, kw, 0);
    if (!bar) {
        if (gStrip) { [gStrip removeFromSuperview]; gStrip = nil; }
        return;
    }
    if (!gStrip) gStrip = [[TTAvatarStrip alloc] initWithFrame:CGRectZero];
    if (gStrip.superview != bar) [bar addSubview:gStrip];

    CGRect br = bar.bounds;
    // 官方头像在左边，先量出它的右边缘，我们的头像紧挨着排
    CGFloat x = 6;
    for (UIView *sub in bar.subviews) {
        if (![sub isKindOfClass:[UIImageView class]]) continue;
        CGRect sr = sub.frame;
        if (sr.origin.x < 60 && sr.size.width > 8 && sr.size.width <= 60) {
            x = CGRectGetMaxX(sr) + 4;
            break;
        }
    }
    CGFloat right = br.size.width - 8;
    // 右边两格文字（「N人 下麦」「N只 在房」）大约各占 60~70pt，让开它们
    for (UIView *sub in bar.subviews) {
        if (![sub isKindOfClass:[UILabel class]]) continue;
        NSString *t = ((UILabel *)sub).text;
        if (![t isKindOfClass:[NSString class]] || !t.length) continue;
        if ([t containsString:@"下麦"] || [t containsString:@"在房"]) {
            right = MIN(right, sub.frame.origin.x - 4);
        }
    }
    if (right - x < 32) { x = 6; right = br.size.width - 8; }
    gStrip.frame = CGRectMake(x, 1, MAX(32, right - x), MAX(18, br.size.height - 2));
    gStrip.items = gArrived;
    [bar bringSubviewToFront:gStrip];
}

// ---------------------------------------------------------------- v25 「复制信息」按钮
//
// 自动缓存删掉之后，进房名单只由你决定：在别人的主页点一下「复制信息」，
// 这个人（uid / 昵称 / 头像 / 签名 / 会员 / 贵族）才会被收进名单。

static UIButton *gCopyBtn;

static UIViewController *TTVTopVC(void) {
    UIWindow *kw = KeyWin();
    UIViewController *vc = kw.rootViewController;
    for (int i = 0; i < 6 && vc; i++) {
        UIViewController *next = vc.presentedViewController;
        if (!next) break;
        vc = next;
    }
    for (int i = 0; i < 4 && vc; i++) {
        if ([vc isKindOfClass:[UINavigationController class]])
            vc = ((UINavigationController *)vc).visibleViewController;
        else if ([vc isKindOfClass:[UITabBarController class]])
            vc = ((UITabBarController *)vc).selectedViewController;
        else break;
    }
    return vc;
}

static BOOL TTVTreeHasText(UIView *v, NSArray *texts, int depth) {
    if (!v || depth < 0) return NO;
    if ([v isKindOfClass:[UILabel class]]) {
        NSString *t = ((UILabel *)v).text;
        if ([t isKindOfClass:[NSString class]] && t.length <= 6) {
            for (NSString *x in texts) if ([t isEqualToString:x]) return YES;
        }
    }
    if ([v isKindOfClass:[UIButton class]]) {
        NSString *t = [((UIButton *)v) titleForState:UIControlStateNormal];
        if ([t isKindOfClass:[NSString class]] && t.length <= 6) {
            for (NSString *x in texts) if ([t isEqualToString:x]) return YES;
        }
    }
    for (UIView *sub in v.subviews) {
        if (TTVTreeHasText(sub, texts, depth - 1)) return YES;
    }
    return NO;
}

static void TTVToast(NSString *msg) {
    UIWindow *kw = KeyWin();
    if (!kw || !msg.length) return;
    UILabel *l = [UILabel new];
    l.text = msg;
    l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    l.textColor = [UIColor whiteColor];
    l.textAlignment = NSTextAlignmentCenter;
    l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.80];
    l.layer.cornerRadius = 9;
    l.layer.cornerCurve = kCACornerCurveContinuous;
    l.clipsToBounds = YES;
    l.numberOfLines = 2;
    CGSize sz = [msg sizeWithAttributes:@{NSFontAttributeName: l.font}];
    CGFloat w = MIN(kw.bounds.size.width - 60, MAX(140, sz.width + 32));
    l.frame = CGRectMake((kw.bounds.size.width - w) / 2.0,
                         kw.bounds.size.height * 0.62, w, 38);
    l.alpha = 0;
    [kw addSubview:l];
    [UIView animateWithDuration:0.16 animations:^{ l.alpha = 1; } completion:^(BOOL f) {
        [UIView animateWithDuration:0.30 delay:1.15 options:0 animations:^{ l.alpha = 0; }
                         completion:^(BOOL f2) { [l removeFromSuperview]; }];
    }];
}

static void TTVDoCopyProfile(void) {
    UIViewController *vc = TTVTopVC();
    id user = vc ? TTVFindUserModel(vc, 3) : nil;
    uint64_t uid = user ? (uint64_t)TTVLLAt(user, @[@"uid", @"userId", @"uid64"]) : 0;
    NSString *nick = user ? TTVStrAt(user, @[@"nickName", @"nickname", @"nick", @"name"]) : nil;

    if (!uid || !nick.length || nick.length > 40) {
        TTVToast(@"没读到这个人，稍等一下再点");
        TLog(ChStat, @"复制信息失败：uid=%llu nick=%@ model=%@", uid, nick ?: @"-",
             user ? NSStringFromClass([user class]) : @"无");
        return;
    }
    if (uid == tt_myUid()) {
        TTVToast(@"这是你自己的主页，不用复制");
        return;
    }

    NSString *sig = TTVStrAt(user, @[@"signature", @"sign", @"intro", @"desc"]);
    NSString *icon = TTVStrAt(user, @[@"icon", @"headIcon", @"avatar", @"faceUrl",
                                         @"headUrl", @"portrait", @"avatarUrl"]);
    NSInteger vip = (NSInteger)TTVLLAt(user, @[@"vipLevel", @"svipLevel", @"superPlayerLevel"]);
    NSInteger noble = (NSInteger)TTVLLAt(user, @[@"nobleLevel", @"nobilityLevel"]);
    if (!noble) {
        @try {
            id v = [user valueForKeyPath:@"nobilityInfo.level"];
            if ([v respondsToSelector:@selector(integerValue)]) noble = [v integerValue];
        } @catch (NSException *e) {}
    }

    GuestCacheLoad();
    BOOL had = (gGuestMap[@(uid)] != nil);
    GuestCachePut(uid, nick, sig, icon, vip, noble);
    TTVToast(had ? [NSString stringWithFormat:@"已更新：%@", nick]
                 : [NSString stringWithFormat:@"已加入名单：%@", nick]);
}

static void TTVSyncCopyButton(void) {
    UIViewController *vc = TTVTopVC();
    if (!vc || !vc.view) { gCopyBtn.hidden = YES; return; }

    id user = TTVFindUserModel(vc, 3);
    uint64_t uid = user ? (uint64_t)TTVLLAt(user, @[@"uid", @"userId", @"uid64"]) : 0;
    NSString *nick = user ? TTVStrAt(user, @[@"nickName", @"nickname", @"nick", @"name"]) : nil;
    uint64_t me = tt_myUid();

    BOOL other = (uid && (!me || uid != me));
    if (!other) {
        // 兜底：页面上有「关注 / + 关注」而 uid 没读到时，也算别人的主页
        other = TTVTreeHasText(vc.view, @[@"关注", @"+ 关注", @"已关注", @"+关注"], 6);
        if (other && !uid) {
            // 没有 uid 就复制不了，等模型到了再说
            gCopyBtn.hidden = YES;
            return;
        }
    }
    if (!other || !nick.length || nick.length > 40) { gCopyBtn.hidden = YES; return; }

    NSString *cn = NSStringFromClass([vc class]);
    if ([cn containsString:@"PersonalCenter"] || [cn containsString:@"Login"]) {
        gCopyBtn.hidden = YES;
        return;
    }

    if (!gCopyBtn) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:@"复制信息" forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        b.backgroundColor = [UIColor colorWithRed:0.145 green:0.388 blue:0.922 alpha:0.94];
        b.layer.cornerRadius = 15;
        b.layer.cornerCurve = kCACornerCurveContinuous;
        TTVTapTarget *tg = [TTVTapTarget new];
        tg.onTap = ^{ TTVDoCopyProfile(); };
        [b addTarget:tg action:@selector(tap:) forControlEvents:UIControlEventTouchUpInside];
        objc_setAssociatedObject(b, "ttv_copy_target", tg, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        gCopyBtn = b;
    }
    if (gCopyBtn.superview != vc.view) {
        [gCopyBtn removeFromSuperview];
        [vc.view addSubview:gCopyBtn];
    }
    CGFloat top = 0;
    if (@available(iOS 11.0, *)) top = vc.view.safeAreaInsets.top;
    gCopyBtn.frame = CGRectMake(vc.view.bounds.size.width - 92, MAX(top + 8, 44), 82, 30);
    [vc.view bringSubviewToFront:gCopyBtn];
    gCopyBtn.hidden = NO;
}

// v26 仅自己可见：判断当前可见页面是不是「自己的」页面。
// 思路：沿 topViewController 找用户模型比 uid；个人中心/我 一定算自己；
// 拿不到模型时看有没有「关注」按钮（别人主页一定有）。默认按「自己」处理。
static void TTVRefreshLookSelfContext(void) {
    if (!FeatOn(FeatSelfOnly)) { gLookSelfCtx = YES; return; }
    BOOL selfPage = YES;
    @try {
        UIWindow *w = KeyWin();
        UIViewController *top = w.rootViewController;
        for (int i = 0; i < 12 && top; i++) {
            UIViewController *nx = nil;
            if (top.presentedViewController) nx = top.presentedViewController;
            else if ([top isKindOfClass:[UINavigationController class]])
                nx = ((UINavigationController *)top).visibleViewController;
            else if ([top isKindOfClass:[UITabBarController class]])
                nx = ((UITabBarController *)top).selectedViewController;
            if (!nx || nx == top) break;
            top = nx;
        }
        if (!top) { gLookSelfCtx = YES; return; }
        NSString *cn = NSStringFromClass([top class]);
        if ([cn containsString:@"PersonalCenter"]) { selfPage = YES; }
        else {
            // 取顶层控制器的用户模型 uid
            uint64_t me = tt_myUid();
            uint64_t uid = 0;
            for (NSString *k in @[@"userInfo", @"user", @"userModel", @"model",
                                  @"profileModel", @"info", @"playerInfo"]) {
                id o = nil;
                @try { o = [top valueForKey:k]; } @catch (NSException *e) { o = nil; }
                if (!o || [o isKindOfClass:[NSNull class]]) continue;
                @try {
                    id u = [o valueForKey:@"uid"];
                    if ([u respondsToSelector:@selector(unsignedLongLongValue)]) {
                        uint64_t x = [u unsignedLongLongValue];
                        if (x) { uid = x; break; }
                    }
                } @catch (NSException *e) {}
            }
            if (uid && me) selfPage = (uid == me);
            else if (uid && !me) selfPage = NO;   // 拿到别人 uid 但还没取到我的 → 谨慎按别人
            else {
                // 兜底：顶层视图里若出现「关注 / 已关注」按钮 → 别人主页
                UIView *vv = top.view;
                for (UIView *b in vv.subviews) {
                    NSString *t = @"";
                    @try { t = [(id)b currentTitle] ?: @""; } @catch (NSException *e) {}
                    if ([t isEqualToString:@"关注"] || [t isEqualToString:@"已关注"] ||
                        [t isEqualToString:@"+ 关注"]) { selfPage = NO; break; }
                }
            }
        }
    } @catch (NSException *e) { selfPage = YES; }
    gLookSelfCtx = selfPage;
}

static void TTVTickBody(void) {
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
    UIWindow *w = KeyWin();
    if (!w) return;

    // v26：先刷新外观伪装的主体上下文（仅自己可见）
    @try { TTVRefreshLookSelfContext(); } @catch (NSException *e) {}

    gSideFound = NO;
    int budget = 3500;
    TTVScanProfile(w, &budget);

    if (gAvatarBadgeOn) TTVUpdateAvatarBadge(gAvatarFoundView);
    else { gAvMemberView.hidden = YES; gAvNobleView.hidden = YES; }

    // 房间成员条头像：只在房间里才找，别在广场也去翻树
    @try { TTVSyncMemberBar(); } @catch (NSException *e) {}

    // 「复制信息」按钮：对象图遍历稍重，三拍查一次（约 1.2 秒）
    static NSInteger tickN;
    if (++tickN % 3 == 0) {
        @try { TTVSyncCopyButton(); } @catch (NSException *e) {}
        // v28：Tab 玻璃周期兜底 —— hook 没接管 / 底栏晚加载时也能补上。
        // 扫描幂等（已有玻璃只校正层级/帧，不重建），命中数不变时不打日志。
        if (FeatOn(FeatTabGlass)) {
            @try { TTVApplyTabGlassNow(); } @catch (NSException *e) {}
        }
    }

    if (!gSideBtn) return;
    UIView *a = gSideAnchor;
    if (!gSideFound || !a || a.window != w) {
        gSideBtn.hidden = YES;
        return;
    }
    CGRect r = [a convertRect:a.bounds toView:w];
    if (r.size.height < 8 || r.size.width < 40) { gSideBtn.hidden = YES; return; }
    if (gSideBtn.superview != w) {
        [gSideBtn removeFromSuperview];
        [w addSubview:gSideBtn];
    }
    [w bringSubviewToFront:gSideBtn];
    gSideBtn.frame = CGRectMake(r.origin.x, CGRectGetMaxY(r) + 2, r.size.width, r.size.height);
    gSideBtn.hidden = NO;
}

static void TTVScheduleTick(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try { TTVTickBody(); } @catch (NSException *e) {
            if (gProfileHits < 5) { gProfileHits++; TLog(ChCrash, @"主页刷新异常：%@", e.reason); }
        }
        TTVScheduleTick();
    });
}

static void InstallProfileTicker(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    gProfileHits = 0;
    TTVInstallSideEntry();
    TTVScheduleTick();
    TLog(ChCore, @"主页刷新已启动（T豆 / 红钻 / ID / 侧边栏入口）");
}

__attribute__((constructor)) static void TTVInit(void) {
    @autoreleasepool {
        gT0 = CFAbsoluteTimeGetCurrent();
        InstallCrashCatcher();
        FeatLoad();
        FakeInitDefaults();
        LookLoad();
        WalletLoad();
        TTVLoadWalletIdentifiers();   // v26：运行时取「我的页余额」控件真实 ID

        NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
        NSInteger build = [u integerForKey:@"ttvc_build"];
        if (build != kBuildNo) {
            [u setInteger:kBuildNo forKey:@"ttvc_build"];
            // v25：自动缓存那套已经删了，旧的「看过的人」名单一并清掉
            [u removeObjectForKey:V18_GUEST_KEY];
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

        // v18：这三件必须在 App 拉广告之前装好，不能等 1.2 秒后的 InstallAllHooks
        @try { InstallSplashKill(); }
        @catch (NSException *e) { TLog(ChSplash, @"开屏接管异常 %@", e.reason); }
        @try { InstallWindowLongPress(); }
        @catch (NSException *e) { TLog(ChCore, @"长按接管异常 %@", e.reason); }
        @try { InstallGuestEngine(); }
        @catch (NSException *e) { TLog(ChStat, @"进房引擎启动异常 %@", e.reason); }
        @try { InstallProfileTicker(); }
        @catch (NSException *e) { TLog(ChCore, @"主页刷新启动异常 %@", e.reason); }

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
