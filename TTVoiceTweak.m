//
//  TTVoiceTweak.m — TT语音 6.90.0 增强模块
//
//  设计原则：
//   1. 每个功能**独立日志**（核心 / 去广告 / 防撤回 / 扫描 / 版本伪装），互不干扰；
//   2. 任何一次 hook 命中、跳过、拦截都留痕，出问题能直接定位到「哪个类哪个方法」；
//   3. 只拦「返回 void + 参数全是对象 + 参数里没有 block」的方法，绝不吞掉回调，
//      避免把 App 卡在启动页或卡在等回调的状态；
//   4. 启动只做最小动作，扫描延后到后台队列，任何异常都被 @try 兜住。
//
//  用法：长按屏幕 0.8 秒 → 打开日志面板
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <string.h>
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
        case FCore:   return 80;
        case FAd:     return 80;
        case FRevoke: return 80;
        case FSpoof:  return 30;
        default:      return 40;
    }
}

static NSString *const kAdKey    = @"ttvc_feat_ad";
static NSString *const kRevKey   = @"ttvc_feat_revoke";
static NSString *const kSpoofKey = @"ttvc_feat_spoof";

static NSMutableArray *gLogs[FCount];
static NSUInteger      gHits[FCount];
static NSUInteger      gSkips[FCount];
static NSObject       *gLock;
static CFAbsoluteTime  gT0;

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

static BOOL FeatLive(TTFeature f) {
    switch (f) {
        case FAd:     return FeatOn(kAdKey, YES);
        case FRevoke: return FeatOn(kRevKey, YES);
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
    NSLog(@"[TTV/%@] %@", FName(f), line);
}

static NSArray *FCopyLogs(TTFeature f) {
    if (!gLock) gLock = [NSObject new];
    @synchronized (gLock) {
        return gLogs[f] ? [gLogs[f] copy] : @[];
    }
}

#pragma mark - 扫描与 hook 引擎
//
//  只处理：返回 void、参数 ≤4、全是对象。
//  「参数里有 block」的方法**一律只记录不拦截**——那些方法通常靠回调推进流程，
//  吞掉会造成启动卡死或界面卡在 loading。

static NSMutableSet *gSeenMethods;
static NSUInteger gAdCand, gRevCand, gAdHook, gRevHook, gClassScanned;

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

    NSMethodSignature *sig = [cls methodSignatureForSelector:sel];
    if (!sig) { (*skipCounter)++; return; }
    if (strcmp(sig.methodReturnType, "v") != 0) { (*skipCounter)++; return; }

    NSUInteger n = sig.numberOfArguments >= 2 ? sig.numberOfArguments - 2 : 0;
    if (n > 4) { (*skipCounter)++; return; }

    for (NSUInteger i = 2; i < sig.numberOfArguments; i++) {
        const char *t = [sig getArgumentTypeAtIndex:i];
        if (!t || t[0] != '@') { (*skipCounter)++; return; }
    }

    BOOL hasBlock = HasBlockArg(sig);
    BOOL canCut = canBlock && !hasBlock;
    IMP orig = method_getImplementation(m);
    NSString *cn = NSStringFromClass(cls);
    NSString *sn = NSStringFromSelector(sel);
    char sigChar = isMeta ? '+' : '-';

    switch (n) {
        case 0: {
            method_setImplementation(m, imp_implementationWithBlock(^(id s) {
                gHits[feat]++;
                BOOL cut = canCut && FeatLive(feat);
                TLog(feat, @"%@ %c[%@ %@]", cut ? @"拦截" : @"命中", sigChar, cn, sn);
                if (!cut) ((void (*)(id, SEL))orig)(s, sel);
            }));
            break;
        }
        case 1: {
            method_setImplementation(m, imp_implementationWithBlock(^(id s, id a1) {
                gHits[feat]++;
                BOOL cut = canCut && FeatLive(feat);
                TLog(feat, @"%@ %c[%@ %@] arg=%@", cut ? @"拦截" : @"命中", sigChar, cn, sn,
                     [a1 isKindOfClass:[NSString class]] ? a1 : NSStringFromClass([a1 class]));
                if (!cut) ((void (*)(id, SEL, id))orig)(s, sel, a1);
            }));
            break;
        }
        case 2: {
            method_setImplementation(m, imp_implementationWithBlock(^(id s, id a1, id a2) {
                gHits[feat]++;
                BOOL cut = canCut && FeatLive(feat);
                TLog(feat, @"%@ %c[%@ %@] a1=%@ a2=%@", cut ? @"拦截" : @"命中", sigChar, cn, sn,
                     [a1 isKindOfClass:[NSString class]] ? a1 : NSStringFromClass([a1 class]),
                     [a2 isKindOfClass:[NSString class]] ? a2 : NSStringFromClass([a2 class]));
                if (!cut) ((void (*)(id, SEL, id, id))orig)(s, sel, a1, a2);
            }));
            break;
        }
        case 3: {
            method_setImplementation(m, imp_implementationWithBlock(^(id s, id a1, id a2, id a3) {
                gHits[feat]++;
                BOOL cut = canCut && FeatLive(feat);
                TLog(feat, @"%@ %c[%@ %@]", cut ? @"拦截" : @"命中", sigChar, cn, sn);
                if (!cut) ((void (*)(id, SEL, id, id, id))orig)(s, sel, a1, a2, a3);
            }));
            break;
        }
        default: {
            method_setImplementation(m, imp_implementationWithBlock(^(id s, id a1, id a2, id a3, id a4) {
                gHits[feat]++;
                BOOL cut = canCut && FeatLive(feat);
                TLog(feat, @"%@ %c[%@ %@]", cut ? @"拦截" : @"命中", sigChar, cn, sn);
                if (!cut) ((void (*)(id, SEL, id, id, id, id))orig)(s, sel, a1, a2, a3, a4);
            }));
            break;
        }
    }
    (*okCounter)++;
}

static BOOL SkipClass(NSString *cn) {
    static NSArray *prefixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        prefixes = @[@"NS", @"UI", @"CA", @"CF", @"__", @"Swift", @"_", @"WK", @"AV", @"SF",
                     @"TTV", @"TTL", @"Core", @"Web", @"MTL", @"GL", @"OS_"];
    });
    for (NSString *p in prefixes) if ([cn hasPrefix:p]) return YES;
    return NO;
}

static void ScanAndHook(void) {
    @autoreleasepool {
        int total = objc_getClassList(NULL, 0);
        if (total <= 0) return;
        Class *list = (Class *)malloc(sizeof(Class) * (size_t)(total + 1));
        if (!list) return;
        total = objc_getClassList(list, total);

        NSUInteger adSkip = 0, revSkip = 0;
        gAdCand = gRevCand = 0;

        for (int i = 0; i < total; i++) {
            Class c = list[i];
            NSString *cn = NSStringFromClass(c);
            if (!cn.length || SkipClass(cn)) continue;

            for (int meta = 0; meta < 2; meta++) {
                Class target = meta ? object_getClass(c) : c;
                unsigned int mc = 0;
                Method *ms = class_copyMethodList(target, &mc);
                if (!ms) continue;
                for (unsigned int j = 0; j < mc; j++) {
                    const char *nm = sel_getName(method_getName(ms[j]));
                    if (!nm) continue;
                    if (strstr(nm, "splash") || strstr(nm, "Splash")) {
                        gAdCand++;
                        // 只掐「展示」：show / present / display 开头。
                        // 加载类（load/request/preload/cache/fetch）只记录不掐，
                        // 因为那条链路经常靠回调推进，掐了会把 App 卡在启动页。
                        BOOL cutOK = (strncmp(nm, "show", 4) == 0) ||
                                     (strncmp(nm, "present", 7) == 0) ||
                                     (strncmp(nm, "display", 7) == 0);
                        HookOne(c, method_getName(ms[j]), meta ? YES : NO, FAd, cutOK, &adSkip, &gAdHook);
                    } else if (strstr(nm, "evoke") || strstr(nm, "ecall")) {
                        gRevCand++;
                        HookOne(c, method_getName(ms[j]), meta ? YES : NO, FRevoke, YES, &revSkip, &gRevHook);
                    }
                }
                free(ms);
                gClassScanned++;
            }
        }
        free(list);
        gSkips[FAd] = adSkip;
        gSkips[FRevoke] = revSkip;
        TLog(FScan, @"扫描完成：类 %lu / 候选 广告 %lu（装上 %lu，跳过 %lu）· 撤回 %lu（装上 %lu，跳过 %lu）",
             (unsigned long)gClassScanned,
             (unsigned long)gAdCand, (unsigned long)gAdHook, (unsigned long)adSkip,
             (unsigned long)gRevCand, (unsigned long)gRevHook, (unsigned long)revSkip);
    }
}

#pragma mark - 版本伪装（6.90.0 已是最新，默认关闭，仅为对照保留）

static NSString *const kFakeShort = @"6.90.0";
static NSString *const kFakeBuild = @"5302557";
static NSString *gRealShort = @"?";
static NSString *gRealBuild = @"?";

static id (*gOrigOIK)(id, SEL, NSString *);
static id SpoofOIK(id self, SEL _cmd, NSString *key) {
    id v = gOrigOIK ? gOrigOIK(self, _cmd, key) : nil;
    if (FeatLive(FSpoof) && self == [NSBundle mainBundle] && [key isKindOfClass:[NSString class]]) {
        if ([key isEqualToString:@"CFBundleShortVersionString"]) return kFakeShort;
        if ([key isEqualToString:@"CFBundleVersion"])            return kFakeBuild;
    }
    return v;
}

static NSDictionary *(*gOrigInfo)(id, SEL);
static NSDictionary *SpoofInfo(id self, SEL _cmd) {
    NSDictionary *d = gOrigInfo ? gOrigInfo(self, _cmd) : nil;
    if (FeatLive(FSpoof) && self == [NSBundle mainBundle] && [d isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *m = [d mutableCopy];
        m[@"CFBundleShortVersionString"] = kFakeShort;
        m[@"CFBundleVersion"]            = kFakeBuild;
        return [m copy];
    }
    return d;
}

static void InstallSpoof(void) {
    Class NB = [NSBundle class];
    Method m1 = class_getInstanceMethod(NB, @selector(objectForInfoDictionaryKey:));
    Method m2 = class_getInstanceMethod(NB, @selector(infoDictionary));
    if (m1) { gOrigOIK = (void *)method_getImplementation(m1); method_setImplementation(m1, (IMP)SpoofOIK); }
    if (m2) { gOrigInfo = (void *)method_getImplementation(m2); method_setImplementation(m2, (IMP)SpoofInfo); }

    id rs = gOrigOIK ? gOrigOIK([NSBundle mainBundle], @selector(objectForInfoDictionaryKey:),
                                @"CFBundleShortVersionString") : nil;
    id rb = gOrigOIK ? gOrigOIK([NSBundle mainBundle], @selector(objectForInfoDictionaryKey:),
                                @"CFBundleVersion") : nil;
    if ([rs isKindOfClass:[NSString class]]) gRealShort = [rs copy];
    if ([rb isKindOfClass:[NSString class]]) gRealBuild = [rb copy];
    TLog(FSpoof, @"拦截已装：真实 %@(%@)，伪装%@（目标 %@/%@）",
         gRealShort, gRealBuild, FeatLive(FSpoof) ? @"开" : @"关", kFakeShort, kFakeBuild);
}

#pragma mark - 报告

static NSString *FeatureReport(TTFeature f) {
    NSMutableString *s = [NSMutableString string];
    NSArray *logs = FCopyLogs(f);
    [s appendFormat:@"【%@】%@ · 命中 %lu · 跳过 %lu · 日志 %lu 条\n",
        FName(f), FeatLive(f) ? @"开" : @"关",
        (unsigned long)gHits[f], (unsigned long)gSkips[f], (unsigned long)logs.count];
    NSUInteger from = logs.count > 14 ? logs.count - 14 : 0;
    if (!logs.count) [s appendString:@"  (还没有日志)\n"];
    for (NSUInteger i = from; i < logs.count; i++) [s appendFormat:@"  %@\n", logs[i]];
    [s appendString:@"\n"];
    return s;
}

static NSString *FullReport(void) {
    NSMutableString *s = [NSMutableString string];
    [s appendString:@"TT 增强 · 独立日志面板\n"];
    [s appendFormat:@"宿主 %@ %@(%@)\n\n",
        [[NSBundle mainBundle] bundleIdentifier], gRealShort, gRealBuild];

    [s appendString:FeatureReport(FCore)];
    [s appendString:FeatureReport(FAd)];
    [s appendString:FeatureReport(FRevoke)];
    [s appendString:FeatureReport(FScan)];
    [s appendString:FeatureReport(FSpoof)];

    [s appendString:@"【怎么看】\n"];
    [s appendString:@"  · 去广告：命中 = 广告方法被调用但放行；拦截 = 已被掐掉\n"];
    [s appendString:@"  · 去广告若仍出开屏：看有没有「跳过」和「参数含 block」，说明那个方法不能在本地掐\n"];
    [s appendString:@"  · 防撤回：撤回一条消息后回来看本页，命中的类/方法名就是 TT 的撤回入口\n"];
    [s appendString:@"  · 扫描：候选多但装上少 = 那些方法返回值/参数不符合安全拦截条件\n"];
    return s;
}

#pragma mark - 面板

@interface TTSPanelVC : UIViewController
@end

@implementation TTSPanelVC {
    UITextView *_tv;
    UILabel *_bar;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"增强 · 独立日志";
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    _tv = [UITextView new];
    _tv.editable = NO;
    _tv.selectable = YES;
    _tv.alwaysBounceVertical = YES;
    _tv.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    _tv.textContainerInset = UIEdgeInsetsMake(10, 10, 10, 10);
    _tv.translatesAutoresizingMaskIntoConstraints = NO;
    _tv.text = FullReport();
    [self.view addSubview:_tv];

    _bar = [UILabel new];
    _bar.font = [UIFont systemFontOfSize:12];
    _bar.textColor = [UIColor secondaryLabelColor];
    _bar.textAlignment = NSTextAlignmentCenter;
    _bar.translatesAutoresizingMaskIntoConstraints = NO;
    _bar.text = @"长按 0.8 秒可再次打开 · 日志可全选复制";
    [self.view addSubview:_bar];

    NSLayoutYAxisAnchor *top = self.view.safeAreaLayoutGuide.topAnchor;
    NSLayoutYAxisAnchor *bot = self.view.safeAreaLayoutGuide.bottomAnchor;
    [NSLayoutConstraint activateConstraints:@[
        [_tv.topAnchor constraintEqualToAnchor:top],
        [_tv.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_tv.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_tv.bottomAnchor constraintEqualToAnchor:_bar.topAnchor],
        [_bar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_bar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_bar.bottomAnchor constraintEqualToAnchor:bot],
        [_bar.heightAnchor constraintEqualToConstant:22],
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
    NSString *ad = FeatOn(kAdKey, YES) ? @"去广告 开" : @"去广告 关";
    NSString *rv = FeatOn(kRevKey, YES) ? @"防撤回 开" : @"防撤回 关";
    _bar.text = [NSString stringWithFormat:@"%@ · %@ · 点右上「复制全部」发我", ad, rv];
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
        if (!w.isHidden && w.alpha > 0.01) best = w;   // 取最后一个可见窗口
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

        Dl_info info;
        NSString *selfPath = @"?";
        if (dladdr((const void *)&TTVInit, &info) && info.dli_fname) {
            selfPath = [NSString stringWithUTF8String:info.dli_fname];
        }
        TLog(FCore, @"模块已加载：%@", selfPath);
        TLog(FCore, @"宿主 %@ %@(%@)，系统 %@",
             [[NSBundle mainBundle] bundleIdentifier],
             [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"],
             [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"],
             [[UIDevice currentDevice] systemVersion]);
        TLog(FCore, @"开关：去广告=%@ 防撤回=%@ 版本伪装=%@",
             FeatOn(kAdKey, YES) ? @"开" : @"关",
             FeatOn(kRevKey, YES) ? @"开" : @"关",
             FeatOn(kSpoofKey, NO) ? @"开" : @"关");

        @try { InstallSpoof(); } @catch (NSException *e) { TLog(FSpoof, @"安装异常 %@", e.reason); }

        // 扫描放到后台，避免拖慢启动
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
            @try { ScanAndHook(); } @catch (NSException *e) { TLog(FScan, @"扫描异常 %@", e.reason); }
        });
        // 兜一次：有些 SDK 的类会晚一点注册
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
            @try { ScanAndHook(); } @catch (NSException *e) { TLog(FScan, @"二次扫描异常 %@", e.reason); }
        });

        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            for (NSNumber *d in @[@2.0, @4.0, @9.0]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                   (int64_t)(d.doubleValue * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    @try { [[TTSPanelHook shared] attach]; } @catch (NSException *e) {
                        TLog(FCore, @"手势安装异常 %@", e.reason);
                    }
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
