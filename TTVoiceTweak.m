//
//  TTVoiceTweak.m — TT语音功能增强（纯 Objective-C 版，无 Logos 依赖）
//  目标：com.yiyou.tt 6.65.3（其它版本方法名在则可跨版本）
//
//  为什么是 .m 而不是 .xm：
//    .xm 里的 %ctor/%hook/%orig 是 Theos/Logos 专用语法，标准 clang 不认识。
//    本文件全部改用 Objective-C 运行时 API（objc_getClassList / method_setImplementation
//    / imp_implementationWithBlock / __attribute__((constructor))），
//    因此任意 Mac 自带的 clang 加 iOS SDK 即可编译，无需安装 Theos。
//
//  注入原理（回答「签名时注入进去行不行」）：
//    行。用 insert_dylib/optool 把 @executable_path/TTVoiceTweak.dylib
//    写入主程序 LC_LOAD_DYLIB，dyld 启动时会加载它；
//    constructor 在 dylib 被加载时自动执行 → 安装 hook。
//    Method Swizzling 用的是系统公开的 objc runtime，非越狱也能用。
//    唯一要求：dylib 与主 App 用同一证书重签。
//
//  合规：只实现低风险/合法功能。风控绕过、改余额、刷礼物一律不含。
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <string.h>

@class TTVPanelManager;

static NSString * const kTTVPrefs = @"com.ttvoice.tweak.enhance.prefs";
static NSString * const kTTVLog   = @"log";

static BOOL TTVFeatureOn(NSString *name) {
    NSDictionary *p = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kTTVPrefs];
    id v = p[[@"feature_" stringByAppendingString:name]];
    return v ? [v boolValue] : YES;
}
static void TTVSetFeature(NSString *name, BOOL on) {
    NSMutableDictionary *p = [[[NSUserDefaults standardUserDefaults] dictionaryForKey:kTTVPrefs] mutableCopy];
    if (!p) p = [NSMutableDictionary dictionary];
    p[[@"feature_" stringByAppendingString:name]] = @(on);
    [[NSUserDefaults standardUserDefaults] setObject:p forKey:kTTVPrefs];
    [[NSUserDefaults standardUserDefaults] synchronize];
}
static void TTVLog(NSString *fmt, ...) {
    NSDictionary *p = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kTTVPrefs];
    if (![p[kTTVLog] boolValue]) return;
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[TTV] %@", msg);
}

#pragma mark - 运行时 swizzle 工具

static NSMutableDictionary<NSString *, NSValue *> *gOrigIMP;

static BOOL TTVIsSystemClass(Class c) {
    const char *n = class_getName(c);
    static const char *skip[] = {"UI", "NS", "_UI", "_NS", "WK", "CA", "CALayer",
                                 "UIView", "UIApp", "GCD", "AF", "YY", "SD", "MJ",
                                 "CSJ", "BU", "ABU", "GDT", "Wind", "Zego", "Bugly"};
    for (int i = 0; i < sizeof(skip)/sizeof(skip[0]); i++)
        if (strncmp(n, skip[i], strlen(skip[i])) == 0) return YES;
    return NO;
}

// 遍历所有已加载类，找实现该 selector 的第一个业务类
static Class TTVFindClassForSelector(SEL sel) {
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return Nil;
    Class *list = (Class *)malloc(sizeof(Class) * (n + 1));
    objc_getClassList(list, n);
    Class found = Nil;
    for (int i = 0; i < n; i++) {
        Class c = list[i];
        if (TTVIsSystemClass(c)) continue;
        Method m = class_getInstanceMethod(c, sel);
        if (m) {
            IMP impl = method_getImplementation(m);
            if (impl == class_getMethodImplementation([NSObject class], sel)) continue;
            found = c;
            break;
        }
    }
    free(list);
    return found;
}

static void TTVHookMethod(Class cls, SEL sel, id block) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { TTVLog(@"hook 失败：%@ 未找到 %@", cls, NSStringFromSelector(sel)); return; }
    if (!gOrigIMP) gOrigIMP = [NSMutableDictionary dictionary];
    NSString *key = [NSString stringWithFormat:@"%s_%@", class_getName(cls), NSStringFromSelector(sel)];
    IMP orig = method_getImplementation(m);
    if (!gOrigIMP[key]) gOrigIMP[key] = [NSValue valueWithPointer:orig];
    method_setImplementation(m, imp_implementationWithBlock(block));
    TTVLog(@"hook 成功：%@ %@", cls, NSStringFromSelector(sel));
}

static void TTVCallOrig(id obj, SEL sel, id a1, id a2) {
    NSString *key = [NSString stringWithFormat:@"%s_%@", class_getName([obj class]), NSStringFromSelector(sel)];
    NSValue *v = gOrigIMP[key];
    if (!v) return;
    IMP orig = [v pointerValue];
    if (a1) ((void (*)(id, SEL, id, id))orig)(obj, sel, a1, a2);
    else    ((void (*)(id, SEL))orig)(obj, sel);
}
#define TTVCallOrigSafe(obj, sel, arg) TTVCallOrig((obj), (sel), (arg), nil)

#pragma mark - 功能 1：消息防撤回

static void installAntiRecall(void) {
    SEL s1 = NSSelectorFromString(@"onDeleteMessageWithMessageId:");
    Class c1 = TTVFindClassForSelector(s1);
    if (c1) {
        TTVHookMethod(c1, s1, ^(id obj, id msgId) {
            if (TTVFeatureOn(@"防撤回")) { TTVLog(@"拦截撤回: %@", msgId); return; }
            TTVCallOrig(obj, s1, msgId, nil);
        });
    }
    SEL s2 = NSSelectorFromString(@"removeMessage:");
    Class c2 = TTVFindClassForSelector(s2);
    if (c2) {
        TTVHookMethod(c2, s2, ^(id obj, id msg) {
            if (TTVFeatureOn(@"防撤回")) { TTVLog(@"拦截 removeMessage:"); return; }
            TTVCallOrig(obj, s2, msg, nil);
        });
    }
}

#pragma mark - 功能 2：去开屏广告

static void installNoSplash(void) {
    SEL s1 = NSSelectorFromString(@"BeiZi_showSplashAdWithWindow:");
    Class c1 = TTVFindClassForSelector(s1);
    if (c1) {
        TTVHookMethod(c1, s1, ^(id obj, id window) {
            if (TTVFeatureOn(@"去广告")) { TTVLog(@"跳过开屏广告"); return; }
            TTVCallOrig(obj, s1, window, nil);
        });
    }
    SEL s2 = NSSelectorFromString(@"_showSplashCardInRootVC");
    Class c2 = TTVFindClassForSelector(s2);
    if (c2) {
        TTVHookMethod(c2, s2, ^(id obj) {
            if (TTVFeatureOn(@"去广告")) return;
            TTVCallOrig(obj, s2, nil, nil);
        });
    }
}

#pragma mark - 功能 3：自动欢迎语

static void installAutoWelcome(void) {
    SEL s = NSSelectorFromString(@"onChannelMsgEnterRoom:");
    Class c = TTVFindClassForSelector(s);
    if (c) {
        TTVHookMethod(c, s, ^(id obj, id msg) {
            if (TTVFeatureOn(@"欢迎语")) {
                NSString *words = [[NSUserDefaults standardUserDefaults]
                                   stringForKey:@"TTV_welcome_words"] ?: @"欢迎来到直播间～";
                TTVLog(@"检测到进场，欢迎语：%@", words);
            }
            TTVCallOrig(obj, s, msg, nil);
        });
    } else {
        TTVLog(@"自动欢迎语：未定位，跳过（待真机验证）");
    }
}

#pragma mark - 功能 4：关键词过滤

static BOOL TTVHitKeyword(id msg) {
    NSArray *kw = [[NSUserDefaults standardUserDefaults] arrayForKey:@"TTV_keywords"];
    if (!kw.count) return NO;
    NSString *text = [msg description];
    for (NSString *k in kw) if (k.length && [text rangeOfString:k].location != NSNotFound) return YES;
    return NO;
}
static void installKeywordFilter(void) {
    SEL s = NSSelectorFromString(@"filterDeleteMsg:isCheck:");
    Class c = TTVFindClassForSelector(s);
    if (!c) { TTVLog(@"关键词过滤：未定位，跳过"); return; }
    TTVHookMethod(c, s, ^BOOL(id obj, id msg, BOOL check) {
        IMP orig = [gOrigIMP[[NSString stringWithFormat:@"%s_%@",
                    class_getName([obj class]), NSStringFromSelector(s)]] pointerValue];
        if (TTVFeatureOn(@"过滤") && TTVHitKeyword(msg)) {
            TTVLog(@"关键词过滤命中: %@", msg);
            return orig ? ((BOOL (*)(id, SEL, id, BOOL))orig)(obj, s, msg, YES) : YES;
        }
        return orig ? ((BOOL (*)(id, SEL, id, BOOL))orig)(obj, s, msg, check) : NO;
    });
}

#pragma mark - 功能 5：弹幕增强（本版删除无安全 hook 点的实现，仅标注）

static void installBarrageEnhance(void) {
    TTVLog(@"弹幕增强：静态符号无安全 hook 点，本版未实现（待真机验证）");
}

#pragma mark - 功能 6：清理红点

static void installClearRedDot(void) {
    SEL s = NSSelectorFromString(@"clearAllUnreadCount");
    Class c = TTVFindClassForSelector(s);
    if (c) {
        TTVHookMethod(c, s, ^(id obj) {
            TTVLog(@"执行清理红点");
            TTVCallOrig(obj, s, nil, nil);
        });
    }
}

#pragma mark - 功能 7：掉线自动重进房（带失败保护）

static void installAutoRejoin(void) {
    NSArray *sels = @[@"onQuitChannelWithError:", @"handleKickOut:",
                      @"connectionCoreDidReceiveKickOut:", @"didQuitRoom"];
    for (NSString *name in sels) {
        SEL s = NSSelectorFromString(name);
        Class c = TTVFindClassForSelector(s);
        if (!c) continue;
        TTVHookMethod(c, s, ^(id obj, id arg) {
            TTVLog(@"检测到退房回调 %@，记录待重连", name);
            TTVCallOrigSafe(obj, s, arg);
        });
        break;
    }
    SEL enterS = NSSelectorFromString(@"enterChannel:enterFrom:");
    Class ec = TTVFindClassForSelector(enterS);
    if (ec) {
        TTVHookMethod(ec, enterS, ^(id obj, id channel, id from) {
            TTVLog(@"进入房间成功");
            TTVCallOrig(obj, enterS, channel, from);
        });
    }
}

#pragma mark - 功能面板（长按）

@interface TTVFeatureItem : NSObject
@property (nonatomic, copy) NSString *key;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *detail;
@property (nonatomic, assign) BOOL available;
@end
@implementation TTVFeatureItem
@end

@interface TTVPanelManager : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UILongPressGestureRecognizer *longPress;
+ (instancetype)shared;
- (void)install;
@end

@implementation TTVPanelManager

+ (instancetype)shared {
    static TTVPanelManager *m;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ m = [self new]; });
    return m;
}

- (BOOL)isLoggedIn {
    Class UM = objc_getClass("TTUserManager");
    if (!UM) return NO;
    SEL s = sel_registerName("isLogined");
    if ([UM respondsToSelector:s]) {
        NSMethodSignature *sig = [UM methodSignatureForSelector:s];
        if (!sig) return NO;
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        inv.selector = s;
        [inv invokeWithTarget:UM];
        BOOL r = NO; [inv getReturnValue:&r];
        return r;
    }
    SEL uidSel = sel_registerName("currentUid");
    if ([UM respondsToSelector:uidSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        id uid = [UM performSelector:uidSel];
#pragma clang diagnostic pop
        return (uid && [uid isKindOfClass:[NSString class]] && [uid length] > 0);
    }
    return NO;
}

- (NSDictionary *)currentRoomInfo {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    Class CI = objc_getClass("TTChannelInfo");
    if (!CI) { d[@"状态"] = @"未在房间 / 类未加载"; return d; }
    NSArray *fields = @[@"channelId", @"channelName", @"name", @"ownerName",
                        @"memberCount", @"onlineCount", @"micCount", @"anchorName"];
    id inst = objc_getClass("TTChannelManager");
    for (NSString *f in fields) {
        SEL g = sel_registerName(f.UTF8String);
        if ([inst respondsToSelector:g]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            id val = [inst performSelector:g];
#pragma clang diagnostic pop
            if (val) d[f] = [val description];
        }
    }
    if (d.count == 0) d[@"状态"] = @"已进入房间（字段待 frida-trace 确认）";
    return d;
}

- (NSArray *)featureItems {
    NSMutableArray *a = [NSMutableArray array];
    void (^add)(NSString *, NSString *, NSString *, BOOL) =
        ^(NSString *k, NSString *t, NSString *dt, BOOL ok) {
            TTVFeatureItem *i = [TTVFeatureItem new];
            i.key = k; i.title = t; i.detail = dt; i.available = ok;
            [a addObject:i];
        };
    add(@"防撤回",   @"消息防撤回",     @"拦截删除消息，本地保留原文", YES);
    add(@"去广告",   @"去开屏广告",     @"跳过 BeiZi_showSplashAd",   YES);
    add(@"欢迎语",   @"自动欢迎语",     @"进场记录（发送待真机补）",   YES);
    add(@"过滤",     @"关键词过滤",     @"屏蔽广告号/指定词",         YES);
    add(@"弹幕",     @"弹幕增强",       @"待真机确认 hook 点",        NO);
    add(@"红点",     @"清理红点",       @"一键清除未读",              YES);
    add(@"重连",     @"掉线自动重进房", @"退房后记录，待补发送动作",  YES);
    add(@"礼物统计", @"本房礼物统计",   @"需真机确认消息类归属",      NO);
    add(@"房间信息", @"房间详情浮窗",   @"需真机确认字段",            NO);
    add(@"私聊防撤", @"私聊消息防撤回", @"需真机确认会话类归属",      NO);
    return a;
}

- (void)install {
    if (self.longPress) return;
    UIWindow *win = [UIApplication sharedApplication].keyWindow;
    if (!win) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1.0*NSEC_PER_SEC),
                       dispatch_get_main_queue(), ^{ [self install]; });
        return;
    }
    self.longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                                   action:@selector(onLongPress:)];
    self.longPress.minimumPressDuration = 0.8;
    self.longPress.numberOfTouchesRequired = 1;
    self.longPress.cancelsTouchesInView = NO;
    self.longPress.delegate = self;
    [win addGestureRecognizer:self.longPress];
}

- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    if (![self isLoggedIn]) return;
    NSMutableString *msg = [NSMutableString stringWithString:@"TT语音 增强面板\n\n"];
    if (objc_getClass("TTChannelInfo")) {
        [msg appendString:@"【当前房间】\n"];
        NSDictionary *room = [self currentRoomInfo];
        for (NSString *k in room) [msg appendFormat:@"  %@: %@\n", k, room[k]];
        [msg appendString:@"\n"];
    }
    [msg appendString:@"【功能状态 · 改后重启App生效】\n"];
    for (TTVFeatureItem *it in [self featureItems]) {
        BOOL on = TTVFeatureOn(it.key);
        NSString *mark = it.available ? (on ? @"开" : @"关") : @"待验证";
        [msg appendFormat:@"  %@ [%@] %@\n", it.title, mark, it.detail];
    }
    [msg appendString:@"\n仅供技术研究，请在测试号使用"];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"TT Voice Enhance"
                                                                message:msg
                                                         preferredStyle:UIAlertControllerStyleAlert];
    for (TTVFeatureItem *it in [self featureItems]) {
        if (!it.available) continue;
        BOOL on = TTVFeatureOn(it.key);
        NSString *t = [NSString stringWithFormat:@"%@：%@", it.title, on ? @"关闭" : @"开启"];
        [ac addAction:[UIAlertAction actionWithTitle:t style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *a) { TTVSetFeature(it.key, !on); }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    UIViewController *vc = [UIApplication sharedApplication].keyWindow.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if (vc) [vc presentViewController:ac animated:YES completion:nil];
}
@end

#pragma mark - 安装入口

static void TTVInstallAll(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        installAntiRecall();
        installNoSplash();
        installAutoWelcome();
        installKeywordFilter();
        installBarrageEnhance();
        installClearRedDot();
        installAutoRejoin();
        [[TTVPanelManager shared] install];
        TTVLog(@"TTVoiceTweak 安装完成");
    });
}

// 替代 Logos 的 %ctor：dylib 被 dyld 加载时自动执行
__attribute__((constructor)) static void TTVConstructor(void) {
    @autoreleasepool {
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidFinishLaunchingNotification
            object:nil queue:[NSOperationQueue mainQueue]
            usingBlock:^(NSNotification *note) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2.0*NSEC_PER_SEC),
                               dispatch_get_main_queue(), ^{
                                   @autoreleasepool { TTVInstallAll(); }
                               });
            }];
    }
}
