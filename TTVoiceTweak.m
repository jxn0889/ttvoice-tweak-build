//
//  TTVoiceTweak.m — TT语音 版本伪装 + 诊断面板
//  目标：com.yiyou.tt 6.65.3
//
//  本版目的单一：验证「服务端是否因客户端版本过旧而拒绝请求」。
//  做法：拦截 NSBundle 的版本读取，让 App 对服务端自称 6.90.0 / build 6562965。
//
//  本版不做任何业务方法 hook（不碰消息、房间、登录链路），
//  目的是「一次只改一个变量」：如果登录通了，就只可能是版本伪装起的作用。
//
//  纯 Objective-C，无 Logos 依赖，任意 iOS SDK + clang 可编译。
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <string.h>

static NSString *const kPrefsKey  = @"com.ttvoice.tweak.enhance.prefs";
static NSString *const kSpoofKey  = @"spoof_version";
static NSString *const kNoAdKey   = @"feature_noad";

// 目标伪装值：6.90.0 为当前线上版本；build 由 6.65.3(3788583) 与 6.85.6(4962345)
// 的增量推算，约 6562965。
static NSString *const kFakeShort = @"6.90.0";
static NSString *const kFakeBuild = @"6562965";

static BOOL        gSpoofOn   = YES;
static NSString *  gRealShort = @"?";
static NSString *  gRealBuild = @"?";
static BOOL        gNoAdOn    = NO;

static NSMutableArray<NSString *> *gLog;

static void TTVLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[TTV] %@", msg);
    if (!gLog) gLog = [NSMutableArray array];
    [gLog addObject:msg];
    if (gLog.count > 60) [gLog removeObjectAtIndex:0];
}
#pragma mark - 版本读取拦截

// -[NSBundle objectForInfoDictionaryKey:]
static id (*gOrigOIK)(id, SEL, NSString *);
static id TTV_oik(id self, SEL _cmd, NSString *key) {
    id v = gOrigOIK ? gOrigOIK(self, _cmd, key) : nil;
    if (gSpoofOn && self == [NSBundle mainBundle] && [key isKindOfClass:[NSString class]]) {
        if ([key isEqualToString:@"CFBundleShortVersionString"]) return kFakeShort;
        if ([key isEqualToString:@"CFBundleVersion"])            return kFakeBuild;
    }
    return v;
}

// -[NSBundle infoDictionary]
static NSDictionary *(*gOrigInfo)(id, SEL);
static NSDictionary *TTV_info(id self, SEL _cmd) {
    NSDictionary *d = gOrigInfo ? gOrigInfo(self, _cmd) : nil;
    if (gSpoofOn && self == [NSBundle mainBundle] && [d isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *m = [d mutableCopy];
        m[@"CFBundleShortVersionString"] = kFakeShort;
        m[@"CFBundleVersion"]            = kFakeBuild;
        return [m copy];
    }
    return d;
}

static void TTVInstallSpoof(void) {
    // 1. 先在「未伪装」状态下读出真实版本，用于面板展示
    gSpoofOn = NO;

    Class NB = [NSBundle class];

    Method mOik = class_getInstanceMethod(NB, @selector(objectForInfoDictionaryKey:));
    if (mOik) {
        gOrigOIK = (void *)method_getImplementation(mOik);
        method_setImplementation(mOik, (IMP)TTV_oik);
    } else {
        TTVLog(@"objectForInfoDictionaryKey: 未找到，版本拦截可能失效");
    }

    Method mInfo = class_getInstanceMethod(NB, @selector(infoDictionary));
    if (mInfo) {
        gOrigInfo = (void *)method_getImplementation(mInfo);
        method_setImplementation(mInfo, (IMP)TTV_info);
    }

    NSBundle *main = [NSBundle mainBundle];
    id rs = gOrigOIK ? gOrigOIK(main, @selector(objectForInfoDictionaryKey:), @"CFBundleShortVersionString") : nil;
    id rb = gOrigOIK ? gOrigOIK(main, @selector(objectForInfoDictionaryKey:), @"CFBundleVersion") : nil;
    if ([rs isKindOfClass:[NSString class]]) gRealShort = [rs copy];
    if ([rb isKindOfClass:[NSString class]]) gRealBuild = [rb copy];

    // 2. 读用户偏好（未设置过则默认开启伪装）
    id pref = [[NSUserDefaults standardUserDefaults] objectForKey:kSpoofKey];
    gSpoofOn = pref ? [pref boolValue] : YES;

    id noad = [[NSUserDefaults standardUserDefaults] objectForKey:kNoAdKey];
    gNoAdOn = noad ? [noad boolValue] : NO;

    TTVLog(@"版本拦截已装：真实 %@(%@) → 上报 %@(%@)，伪装%@",
           gRealShort, gRealBuild, kFakeShort, kFakeBuild, gSpoofOn ? @"开启" : @"关闭");
}

static void TTVSetSpoof(BOOL on) {
    gSpoofOn = on;
    [[NSUserDefaults standardUserDefaults] setObject:@(on) forKey:kSpoofKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    TTVLog(@"版本伪装 → %@", on ? @"开启" : @"关闭");
}
#pragma mark - 去开屏广告（唯一的业务 hook，且只拦广告 SDK 调用）

static void (*gOrigSplash)(id, SEL, id);
static void TTV_splash(id self, SEL _cmd, id win) {
    if (gNoAdOn) { TTVLog(@"跳过开屏广告"); return; }
    if (gOrigSplash) gOrigSplash(self, _cmd, win);
}

static void TTVInstallNoAd(void) {
    SEL s = NSSelectorFromString(@"BeiZi_showSplashAdWithWindow:");
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (n + 1));
    objc_getClassList(list, n);
    for (int i = 0; i < n; i++) {
        Class c = list[i];
        const char *nm = class_getName(c);
        if (!nm || strncmp(nm, "BeiZi", 5) != 0) continue;
        Method m = class_getInstanceMethod(c, s);
        if (!m) continue;
        gOrigSplash = (void *)method_getImplementation(m);
        method_setImplementation(m, (IMP)TTV_splash);
        TTVLog(@"去广告 hook 已装：%s", nm);
        break;
    }
    free(list);
}

#pragma mark - 诊断面板

@interface TTVPanel : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UILongPressGestureRecognizer *lp;
+ (instancetype)shared;
- (void)install;
@end

@implementation TTVPanel

+ (instancetype)shared {
    static TTVPanel *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [self new]; });
    return s;
}

- (void)install {
    if (self.lp) return;
    UIWindow *win = [UIApplication sharedApplication].keyWindow;
    if (!win) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [self install]; });
        return;
    }
    self.lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLongPress:)];
    self.lp.minimumPressDuration = 0.8;
    self.lp.numberOfTouchesRequired = 1;
    self.lp.cancelsTouchesInView = NO;
    self.lp.delegate = self;
    [win addGestureRecognizer:self.lp];
    TTVLog(@"面板手势已装");
}
- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;

    // 实时读一遍，确认拦截真的生效
    NSString *liveShort = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    NSString *liveBuild = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"];

    NSMutableString *msg = [NSMutableString string];
    [msg appendString:@"【版本信息】\n"];
    [msg appendFormat:@"  真实版本：%@ (%@)\n", gRealShort, gRealBuild];
    [msg appendFormat:@"  当前上报：%@ (%@)\n", liveShort ?: @"?", liveBuild ?: @"?"];
    [msg appendFormat:@"  伪装状态：%@\n\n", gSpoofOn ? @"开启" : @"关闭"];

    [msg appendString:@"【说明】\n"];
    if (gSpoofOn) {
        [msg appendString:@"  若登录仍失败，说明版本号并非读自\n  Info.plist，或服务端另有校验维度。\n\n"];
    } else {
        [msg appendString:@"  已关闭伪装，此时上报的是真实版本。\n  可用来对比两种状态下的登录结果。\n\n"];
    }

    [msg appendFormat:@"【去广告】%@\n\n", gNoAdOn ? @"开" : @"关"];

    if (gLog.count) {
        [msg appendString:@"【最近日志】\n"];
        NSInteger start = MAX(0, (NSInteger)gLog.count - 8);
        for (NSInteger i = start; i < (NSInteger)gLog.count; i++) {
            [msg appendFormat:@"  %@\n", gLog[i]];
        }
    }

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"TT Voice Enhance"
                                                                message:msg
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:(gSpoofOn ? @"关闭版本伪装" : @"开启版本伪装")
                                         style:UIAlertActionStyleDestructive
                                       handler:^(UIAlertAction *a) {
        TTVSetSpoof(!gSpoofOn);
        UIAlertController *tip = [UIAlertController alertControllerWithTitle:@"已切换"
                                                                     message:@"需要完全退出 App 再重开才生效。"
                                                              preferredStyle:UIAlertControllerStyleAlert];
        [tip addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        UIViewController *vc = [UIApplication sharedApplication].keyWindow.rootViewController;
        while (vc.presentedViewController) vc = vc.presentedViewController;
        [vc presentViewController:tip animated:YES completion:nil];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:(gNoAdOn ? @"去广告：关闭" : @"去广告：开启")
                                         style:UIAlertActionStyleDefault
                                       handler:^(UIAlertAction *a) {
        gNoAdOn = !gNoAdOn;
        [[NSUserDefaults standardUserDefaults] setObject:@(gNoAdOn) forKey:kNoAdKey];
        [[NSUserDefaults standardUserDefaults] synchronize];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];

    UIViewController *vc = [UIApplication sharedApplication].keyWindow.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if (vc) [vc presentViewController:ac animated:YES completion:nil];
}

@end

#pragma mark - 入口

__attribute__((constructor)) static void TTVInit(void) {
    @autoreleasepool {
        // 版本拦截必须立刻装：dylib 的 constructor 早于 App 的任何代码，
        // 这样 App 第一次读版本就已经被改掉了。
        TTVInstallSpoof();
        TTVInstallNoAd();

        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                @autoreleasepool { [[TTVPanel shared] install]; }
            });
        }];
    }
}
