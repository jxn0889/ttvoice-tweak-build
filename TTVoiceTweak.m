//
//  TTVoiceTweak.m — TT语音 修复 + 取证 一体版（v3，纯 Objective-C）
//  目标：com.yiyou.tt 6.65.3
//
//  这一版解决三个问题：
//    A. 证书没有 group.guildrealtimevoice.tt.com 授权 → App Group 容器为 nil
//       → 运行时虚拟化：把 group.* 容器重定向到 App 沙盒内，把 group 域的
//         NSUserDefaults 重映射成普通 suite（可真正落盘）。登录票据才存得住。
//    B. 需要知道「证书到底给了什么权限」→ 直接解析 embedded.mobileprovision，
//       并用 SecTask 读内核实际授予的 entitlements。
//    C. 需要知道「登录请求到底被谁挡了」→ hook NSURLSession / NSURLConnection，
//       把每条请求的 URL、状态码、错误码、响应前缀记进环形缓冲，面板里能看。
//
//  全部走 objc runtime + C 函数替换，不依赖 Logos，clang 直接可编。
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <string.h>
#import <stdlib.h>
#import <time.h>
#import <dlfcn.h>

#pragma mark - SecTask 运行时解析（不链接 Security.framework，用 dlopen 取符号）

typedef struct __SecTask *SecTaskRef;
typedef SecTaskRef (*TTVSecTaskCreateFn)(CFAllocatorRef);
typedef CFTypeRef (*TTVSecTaskCopyEntFn)(SecTaskRef, CFStringRef, CFErrorRef *);

static TTVSecTaskCreateFn gSecTaskCreate;
static TTVSecTaskCopyEntFn gSecTaskCopyEnt;

static void TTVLoadSecurityOnce(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW);
        if (!h) return;
        gSecTaskCreate = (TTVSecTaskCreateFn)dlsym(h, "SecTaskCreateFromSelf");
        gSecTaskCopyEnt = (TTVSecTaskCopyEntFn)dlsym(h, "SecTaskCopyValueForEntitlement");
    });
}

#define TTV_GROUP_ID @"group.guildrealtimevoice.tt.com"

#pragma mark - 小工具

static NSString *TTVNow(void) {
    time_t t = time(NULL);
    struct tm tmv;
    localtime_r(&t, &tmv);
    char b[16];
    strftime(b, sizeof(b), "%H:%M:%S", &tmv);
    return [NSString stringWithUTF8String:b];
}

static NSString *TTVClip(NSString *s, NSUInteger n) {
    if (![s isKindOfClass:[NSString class]]) s = [s description];
    if (!s) return @"(nil)";
    if (s.length <= n) return s;
    return [[s substringToIndex:n] stringByAppendingString:@"…"];
}

static NSString *TTVBytesPrefix(NSData *d, NSUInteger n) {
    if (!d.length) return @"";
    NSUInteger len = MIN(d.length, n);
    const unsigned char *p = (const unsigned char *)d.bytes;
    NSMutableString *hex = [NSMutableString string];
    NSMutableString *asc = [NSMutableString string];
    for (NSUInteger i = 0; i < len; i++) {
        [hex appendFormat:@"%02x", p[i]];
        [asc appendFormat:@"%c", (p[i] >= 32 && p[i] < 127) ? p[i] : '.'];
    }
    return [NSString stringWithFormat:@"%@ |%@|", hex, asc];
}

#pragma mark - 网络日志环形缓冲

static NSMutableArray<NSString *> *gNet;
static NSLock *gNetLock;

static void TTVNetLog(NSString *line) {
    if (!line.length) return;
    if (!gNetLock) gNetLock = [NSLock new];
    [gNetLock lock];
    if (!gNet) gNet = [NSMutableArray array];
    [gNet addObject:[NSString stringWithFormat:@"%@ %@", TTVNow(), line]];
    while (gNet.count > 120) [gNet removeObjectAtIndex:0];
    [gNetLock unlock];
    NSLog(@"[TTVNET] %@", line);
}

static NSArray<NSString *> *TTVNetSnapshot(void) {
    if (!gNetLock) gNetLock = [NSLock new];
    [gNetLock lock];
    NSArray *copy = [gNet copy] ?: @[];
    [gNetLock unlock];
    return copy;
}

#pragma mark - A1. App Group 虚拟化

// 沙盒内的替代根目录
static NSString *TTVGroupRoot(void) {
    static NSString *root;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *lib = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory,
                                                            NSUserDomainMask, YES) firstObject];
        if (!lib.length) lib = NSHomeDirectory();
        root = [lib stringByAppendingPathComponent:@"TTVGroupStore"];
        [[NSFileManager defaultManager] createDirectoryAtPath:root
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:NULL];
    });
    return root;
}

// group.foo.bar → ttvgrp.foo.bar（普通 suite 才能落盘）
static NSString *TTVRemapSuite(NSString *suite) {
    if (![suite isKindOfClass:[NSString class]] || !suite.length) return suite;
    if ([suite hasPrefix:@"group."]) {
        return [@"ttvgrp." stringByAppendingString:[suite substringFromIndex:6]];
    }
    return suite;
}

static NSURL *(*o_containerURL)(id, SEL, NSString *);
static NSURL *h_containerURL(id self, SEL _cmd, NSString *gid) {
    NSURL *real = o_containerURL ? o_containerURL(self, _cmd, gid) : nil;
    if (real) return real;   // 真授权正常时绝不干扰
    if (!gid.length) return nil;
    NSString *dir = [TTVGroupRoot() stringByAppendingPathComponent:gid];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    static dispatch_once_t onceLog;
    dispatch_once(&onceLog, ^{
        TTVNetLog([NSString stringWithFormat:@"[FIX] App Group 虚拟化 → %@", dir]);
    });
    return [NSURL fileURLWithPath:dir isDirectory:YES];
}

static id (*o_initSuite)(id, SEL, NSString *);
static id h_initSuite(id self, SEL _cmd, NSString *suite) {
    return o_initSuite(self, _cmd, TTVRemapSuite(suite));
}

static void TTVInstallGroupFix(void) {
    Class fm = [NSFileManager class];
    Method m = class_getInstanceMethod(fm, @selector(containerURLForSecurityApplicationGroupIdentifier:));
    if (m) {
        o_containerURL = (NSURL *(*)(id, SEL, NSString *))method_getImplementation(m);
        method_setImplementation(m, (IMP)h_containerURL);
    }
    Class ud = [NSUserDefaults class];
    Method m2 = class_getInstanceMethod(ud, @selector(initWithSuiteName:));
    if (m2) {
        o_initSuite = (id (*)(id, SEL, NSString *))method_getImplementation(m2);
        method_setImplementation(m2, (IMP)h_initSuite);
    }
    NSLog(@"[TTV] App Group 虚拟化已装 container=%p suite=%p", o_containerURL, o_initSuite);
}

#pragma mark - B. 描述文件取证

static NSString *TTVEntitlementLine(NSString *key) {
    TTVLoadSecurityOnce();
    if (!gSecTaskCreate || !gSecTaskCopyEnt) {
        return [NSString stringWithFormat:@"    %@ = (Security 符号不可用)\n", key];
    }
    SecTaskRef task = gSecTaskCreate(kCFAllocatorDefault);
    if (!task) return [NSString stringWithFormat:@"    %@ = (SecTask 创建失败)\n", key];
    CFTypeRef v = gSecTaskCopyEnt(task, (__bridge CFStringRef)key, NULL);
    CFRelease(task);
    if (!v) return [NSString stringWithFormat:@"    %@ = nil\n", key];
    id obj = (__bridge_transfer id)v;
    return [NSString stringWithFormat:@"    %@ = %@\n", key, TTVClip([obj description], 150)];
}

static NSDictionary *TTVProvisionPlist(void) {
    NSString *p = [[NSBundle mainBundle] pathForResource:@"embedded" ofType:@"mobileprovision"];
    if (!p) return nil;
    NSData *d = [NSData dataWithContentsOfFile:p];
    if (!d.length) return nil;
    const char *b = (const char *)d.bytes;
    NSUInteger n = d.length;
    NSUInteger start = NSNotFound, end = NSNotFound;
    for (NSUInteger i = 0; i + 8 < n; i++) {
        if (start == NSNotFound && memcmp(b + i, "<?xml", 5) == 0) start = i;
        if (start != NSNotFound && memcmp(b + i, "</plist>", 8) == 0) { end = i + 8; break; }
    }
    if (start == NSNotFound || end == NSNotFound) return nil;
    NSData *xml = [d subdataWithRange:NSMakeRange(start, end - start)];
    id plist = [NSPropertyListSerialization propertyListWithData:xml
                                                        options:NSPropertyListImmutable
                                                         format:NULL
                                                          error:NULL];
    return [plist isKindOfClass:[NSDictionary class]] ? plist : nil;
}

static NSString *TTVProvisionSummary(void) {
    NSMutableString *s = [NSMutableString string];
    NSDictionary *pl = TTVProvisionPlist();
    if (!pl) {
        [s appendString:@"  未能解析 embedded.mobileprovision（可能被签名工具剥掉）\n"];
        return s;
    }
    [s appendFormat:@"  名称     : %@\n", pl[@"Name"] ?: @"-"];
    [s appendFormat:@"  TeamID   : %@\n", TTVClip([pl[@"TeamIdentifier"] description], 60)];
    [s appendFormat:@"  企业证书 : %@\n", [pl[@"ProvisionsAllDevices"] boolValue] ? @"是（In-House）" : @"否"];
    NSDate *exp = pl[@"ExpirationDate"];
    [s appendFormat:@"  到期     : %@\n", exp ? [exp description] : @"-"];
    NSArray *devs = pl[@"ProvisionedDevices"];
    [s appendFormat:@"  设备数   : %lu", (unsigned long)devs.count];
    if (devs.count && devs.count <= 3) [s appendFormat:@"  %@", [devs componentsJoinedByString:@","]];
    [s appendString:@"\n"];

    NSDictionary *ent = pl[@"Entitlements"];
    if (![ent isKindOfClass:[NSDictionary class]]) {
        [s appendString:@"  Entitlements 段落缺失\n"];
        return s;
    }
    NSArray *keys = @[@"application-identifier",
                      @"com.apple.developer.team-identifier",
                      @"keychain-access-groups",
                      @"com.apple.security.application-groups",
                      @"aps-environment",
                      @"com.apple.developer.associated-domains",
                      @"get-task-allow",
                      @"beta-reports-active"];
    for (NSString *k in keys) {
        id v = ent[k];
        [s appendFormat:@"    %@ = %@\n", k, v ? TTVClip([v description], 150) : @"(无)"];
    }
    NSArray *grp = ent[@"com.apple.security.application-groups"];
    BOOL hasTT = NO;
    for (id g in grp) if ([g isEqual:TTV_GROUP_ID]) hasTT = YES;
    [s appendFormat:@"  → TT 所需 group %@ : %@\n", TTV_GROUP_ID, hasTT ? @"有" : @"缺失"];
    return s;
}

#pragma mark - 运行时 entitlements

static NSString *TTVRuntimeEntitlements(void) {
    NSMutableString *s = [NSMutableString string];
    [s appendString:TTVEntitlementLine(@"application-identifier")];
    [s appendString:TTVEntitlementLine(@"com.apple.developer.team-identifier")];
    [s appendString:TTVEntitlementLine(@"keychain-access-groups")];
    [s appendString:TTVEntitlementLine(@"com.apple.security.application-groups")];
    [s appendString:TTVEntitlementLine(@"aps-environment")];
    [s appendString:TTVEntitlementLine(@"get-task-allow")];
    [s appendString:TTVEntitlementLine(@"com.apple.developer.associated-domains")];
    return s;
}
#pragma mark - C. 网络抓包（NSURLSession / NSURLConnection）

static NSString *TTVDescReq(NSURLRequest *r) {
    NSString *m = r.HTTPMethod ?: @"GET";
    NSString *u = TTVClip(r.URL.absoluteString, 130);
    NSMutableString *s = [NSMutableString stringWithFormat:@"→ %@ %@", m, u];
    NSData *body = r.HTTPBody;
    if (body.length) {
        [s appendFormat:@"  body=%luB %@", (unsigned long)body.length, TTVBytesPrefix(body, 40)];
    } else if (r.HTTPBodyStream) {
        [s appendString:@"  body=stream"];
    }
    return s;
}

static NSString *TTVDescResp(NSURLRequest *r, NSURLResponse *resp, NSData *d, NSError *e) {
    NSString *u = TTVClip(r.URL.absoluteString, 90);
    if (e) {
        return [NSString stringWithFormat:@"← %@  ERROR [%@ %ld] %@", u, e.domain, (long)e.code,
                TTVClip(e.localizedDescription, 60)];
    }
    NSHTTPURLResponse *h = [resp isKindOfClass:[NSHTTPURLResponse class]] ? (id)resp : nil;
    NSString *body = @"";
    if (d.length) {
        NSData *pre = [d subdataWithRange:NSMakeRange(0, MIN(d.length, 180))];
        NSString *txt = [[NSString alloc] initWithData:pre encoding:NSUTF8StringEncoding];
        body = txt.length ? [txt stringByReplacingOccurrencesOfString:@"\n" withString:@" "]
                          : TTVBytesPrefix(pre, 40);
    }
    return [NSString stringWithFormat:@"← %@  %ld  %luB  %@", u, (long)h.statusCode,
            (unsigned long)d.length, TTVClip(body, 180)];
}

static NSURLSessionDataTask *(*o_dtReqH)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *));
static NSURLSessionDataTask *h_dtReqH(id self, SEL _cmd, NSURLRequest *req,
                                      void (^h)(NSData *, NSURLResponse *, NSError *)) {
    TTVNetLog(TTVDescReq(req));
    void (^w)(NSData *, NSURLResponse *, NSError *) = ^(NSData *d, NSURLResponse *resp, NSError *e) {
        TTVNetLog(TTVDescResp(req, resp, d, e));
        if (h) h(d, resp, e);
    };
    return o_dtReqH(self, _cmd, req, h ? w : nil);
}

static NSURLSessionDataTask *(*o_dtReq)(id, SEL, NSURLRequest *);
static NSURLSessionDataTask *h_dtReq(id self, SEL _cmd, NSURLRequest *req) {
    TTVNetLog([TTVDescReq(req) stringByAppendingString:@"  (delegate)"]);
    return o_dtReq(self, _cmd, req);
}

static void (*o_connAsync)(id, SEL, NSURLRequest *, NSOperationQueue *,
                           void (^)(NSURLResponse *, NSData *, NSError *));
static void h_connAsync(id self, SEL _cmd, NSURLRequest *req, NSOperationQueue *q,
                        void (^h)(NSURLResponse *, NSData *, NSError *)) {
    TTVNetLog([TTVDescReq(req) stringByAppendingString:@"  (NSURLConnection)"]);
    void (^w)(NSURLResponse *, NSData *, NSError *) = ^(NSURLResponse *resp, NSData *d, NSError *e) {
        TTVNetLog(TTVDescResp(req, resp, d, e));
        if (h) h(resp, d, e);
    };
    o_connAsync(self, _cmd, req, q, h ? w : nil);
}

static NSData *(*o_connSync)(id, SEL, NSURLRequest *, NSURLResponse **, NSError **);
static NSData *h_connSync(id self, SEL _cmd, NSURLRequest *req, NSURLResponse **resp, NSError **err) {
    TTVNetLog([TTVDescReq(req) stringByAppendingString:@"  (sync)"]);
    NSData *d = o_connSync(self, _cmd, req, resp, err);
    TTVNetLog(TTVDescResp(req, resp ? *resp : nil, d, err ? *err : nil));
    return d;
}

static void TTVInstallNetSniffer(void) {
    Class s = [NSURLSession class];
    Method m1 = class_getInstanceMethod(s, @selector(dataTaskWithRequest:completionHandler:));
    if (m1) {
        o_dtReqH = (NSURLSessionDataTask * (*)(id, SEL, NSURLRequest *,
                    void (^)(NSData *, NSURLResponse *, NSError *)))method_getImplementation(m1);
        method_setImplementation(m1, (IMP)h_dtReqH);
    }
    Method m2 = class_getInstanceMethod(s, @selector(dataTaskWithRequest:));
    if (m2) {
        o_dtReq = (NSURLSessionDataTask * (*)(id, SEL, NSURLRequest *))method_getImplementation(m2);
        method_setImplementation(m2, (IMP)h_dtReq);
    }
    Class c = [NSURLConnection class];
    Method m3 = class_getClassMethod(c, @selector(sendAsynchronousRequest:queue:completionHandler:));
    if (m3) {
        o_connAsync = (void (*)(id, SEL, NSURLRequest *, NSOperationQueue *,
                       void (^)(NSURLResponse *, NSData *, NSError *)))method_getImplementation(m3);
        method_setImplementation(m3, (IMP)h_connAsync);
    }
    Method m4 = class_getClassMethod(c, @selector(sendSynchronousRequest:returningResponse:error:));
    if (m4) {
        o_connSync = (NSData * (*)(id, SEL, NSURLRequest *, NSURLResponse **, NSError **))method_getImplementation(m4);
        method_setImplementation(m4, (IMP)h_connSync);
    }
    TTVNetLog(@"[TTV] 网络抓包已装");
}
#pragma mark - D. 功能层

static NSString * const kTTVPrefs = @"com.ttvoice.tweak.enhance.prefs";

static BOOL TTVFeatureOn(NSString *name) {
    NSDictionary *p = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kTTVPrefs];
    id v = p[[@"feature_" stringByAppendingString:name]];
    return v ? [v boolValue] : YES;
}

static NSMutableDictionary<NSString *, NSValue *> *gOrigIMP;

static BOOL TTVIsSystemClass(Class c) {
    const char *n = class_getName(c);
    if (!n) return YES;
    static const char *skip[] = {"UI", "NS", "_UI", "_NS", "WK", "CA", "CALayer", "GCD",
                                 "AF", "YY", "SD", "MJ", "CSJ", "BU", "ABU", "GDT",
                                 "Wind", "Zego", "Bugly", "PB", "GPB"};
    for (int i = 0; i < sizeof(skip) / sizeof(skip[0]); i++)
        if (strncmp(n, skip[i], strlen(skip[i])) == 0) return YES;
    return NO;
}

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
        if (m) { found = c; break; }
    }
    free(list);
    return found;
}

static NSString *TTVKey(Class c, SEL s) {
    return [NSString stringWithFormat:@"%s_%@", class_getName(c), NSStringFromSelector(s)];
}

static IMP TTVOrig(Class c, SEL s) {
    if (!gOrigIMP) return NULL;
    return [gOrigIMP[TTVKey(c, s)] pointerValue];
}

static void TTVHookMethod(Class cls, SEL sel, id block) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    if (!gOrigIMP) gOrigIMP = [NSMutableDictionary dictionary];
    IMP orig = method_getImplementation(m);
    NSString *k = TTVKey(cls, sel);
    if (!gOrigIMP[k]) gOrigIMP[k] = [NSValue valueWithPointer:orig];
    method_setImplementation(m, imp_implementationWithBlock(block));
}

static void installAntiRecall(void) {
    SEL s1 = NSSelectorFromString(@"onDeleteMessageWithMessageId:");
    Class c1 = TTVFindClassForSelector(s1);
    if (c1) {
        TTVHookMethod(c1, s1, ^(id obj, id msgId) {
            if (TTVFeatureOn(@"防撤回")) return;
            IMP o = TTVOrig(c1, s1);
            if (o) ((void (*)(id, SEL, id))o)(obj, s1, msgId);
        });
    }
    SEL s2 = NSSelectorFromString(@"removeMessage:");
    Class c2 = TTVFindClassForSelector(s2);
    if (c2) {
        TTVHookMethod(c2, s2, ^(id obj, id msg) {
            if (TTVFeatureOn(@"防撤回")) return;
            IMP o = TTVOrig(c2, s2);
            if (o) ((void (*)(id, SEL, id))o)(obj, s2, msg);
        });
    }
}

static void installNoSplash(void) {
    SEL s1 = NSSelectorFromString(@"BeiZi_showSplashAdWithWindow:");
    Class c1 = TTVFindClassForSelector(s1);
    if (c1) {
        TTVHookMethod(c1, s1, ^(id obj, id window) {
            if (TTVFeatureOn(@"去广告")) return;
            IMP o = TTVOrig(c1, s1);
            if (o) ((void (*)(id, SEL, id))o)(obj, s1, window);
        });
    }
    SEL s2 = NSSelectorFromString(@"_showSplashCardInRootVC");
    Class c2 = TTVFindClassForSelector(s2);
    if (c2) {
        TTVHookMethod(c2, s2, ^(id obj) {
            if (TTVFeatureOn(@"去广告")) return;
            IMP o = TTVOrig(c2, s2);
            if (o) ((void (*)(id, SEL))o)(obj, s2);
        });
    }
}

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
    if (!c) return;
    TTVHookMethod(c, s, ^BOOL(id obj, id msg, BOOL check) {
        IMP o = TTVOrig(c, s);
        if (TTVFeatureOn(@"过滤") && TTVHitKeyword(msg)) {
            return o ? ((BOOL (*)(id, SEL, id, BOOL))o)(obj, s, msg, YES) : YES;
        }
        return o ? ((BOOL (*)(id, SEL, id, BOOL))o)(obj, s, msg, check) : NO;
    });
}

static void installClearRedDot(void) {
    SEL s = NSSelectorFromString(@"clearAllUnreadCount");
    Class c = TTVFindClassForSelector(s);
    if (!c) return;
    TTVHookMethod(c, s, ^(id obj) {
        IMP o = TTVOrig(c, s);
        if (o) ((void (*)(id, SEL))o)(obj, s);
    });
}

static void installTrackRoom(void) {
    SEL s = NSSelectorFromString(@"enterChannel:enterFrom:");
    Class c = TTVFindClassForSelector(s);
    if (!c) return;
    TTVHookMethod(c, s, ^(id obj, id ch, id from) {
        IMP o = TTVOrig(c, s);
        if (o) ((void (*)(id, SEL, id, id))o)(obj, s, ch, from);
    });
}
#pragma mark - E. 面板

@interface TTVVC : UIViewController
@property (nonatomic, strong) UITextView *tv;
@property (nonatomic, strong) UIStackView *stack;
@end

@interface TTVPanel : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UILongPressGestureRecognizer *lp;
+ (instancetype)shared;
- (void)install;
@end

@implementation TTVVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    CGFloat w = self.view.bounds.size.width;
    CGFloat h = self.view.bounds.size.height;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 44, w - 32, 30)];
    title.text = @"TT Voice 修复 + 诊断";
    title.font = [UIFont boldSystemFontOfSize:19];
    title.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:title];

    self.stack = [[UIStackView alloc] initWithFrame:CGRectMake(12, 80, w - 24, 44)];
    self.stack.axis = UILayoutConstraintAxisHorizontal;
    self.stack.distribution = UIStackViewDistributionFillEqually;
    self.stack.spacing = 8;
    self.stack.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:self.stack];

    NSArray *titles = @[@"刷新", @"清空日志", @"关闭"];
    NSArray *sels = @[@"doRefresh", @"doClear", @"doClose"];
    for (NSUInteger i = 0; i < titles.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:titles[i] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont boldSystemFontOfSize:15];
        b.backgroundColor = (i == 0) ? [UIColor systemBlueColor] : [UIColor tertiarySystemBackgroundColor];
        [b setTitleColor:(i == 0 ? [UIColor whiteColor] : [UIColor labelColor]) forState:UIControlStateNormal];
        b.layer.cornerRadius = 10;
        SEL sel = NSSelectorFromString(sels[i]);
        [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
        [self.stack addArrangedSubview:b];
    }

    self.tv = [[UITextView alloc] initWithFrame:CGRectMake(8, 132, w - 16, h - 180)];
    self.tv.editable = NO;
    self.tv.font = [UIFont fontWithName:@"Menlo" size:10.5] ?: [UIFont systemFontOfSize:10.5];
    self.tv.backgroundColor = [UIColor secondarySystemBackgroundColor];
    self.tv.layer.cornerRadius = 8;
    self.tv.textContainerInset = UIEdgeInsetsMake(8, 8, 8, 8);
    self.tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.tv];

    [self doRefresh];
}

- (void)doClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)doClear {
    if (!gNetLock) gNetLock = [NSLock new];
    [gNetLock lock];
    [gNet removeAllObjects];
    [gNetLock unlock];
    [self doRefresh];
}

- (void)doRefresh {
    NSMutableString *s = [NSMutableString string];
    NSBundle *main = [NSBundle mainBundle];

    [s appendString:@"【身份】\n"];
    [s appendFormat:@"  Bundle ID : %@\n", [main bundleIdentifier]];
    [s appendFormat:@"  版本      : %@ (%@)\n",
        [main objectForInfoDictionaryKey:@"CFBundleShortVersionString"],
        [main objectForInfoDictionaryKey:@"CFBundleVersion"]];
    [s appendFormat:@"  沙盒      : %@\n", NSHomeDirectory()];

    [s appendString:@"\n【描述文件真实授权】\n"];
    [s appendString:TTVProvisionSummary()];

    [s appendString:@"\n【运行时实际 entitlements】\n"];
    [s appendString:TTVRuntimeEntitlements()];

    [s appendString:@"\n【App Group 现状】\n"];
    NSURL *real = o_containerURL ? o_containerURL([NSFileManager defaultManager],
                    @selector(containerURLForSecurityApplicationGroupIdentifier:), TTV_GROUP_ID) : nil;
    [s appendFormat:@"  系统原始 : %@\n", real.path ?: @"nil（证书无此授权）"];
    NSURL *now = [[NSFileManager defaultManager] containerURLForSecurityApplicationGroupIdentifier:TTV_GROUP_ID];
    [s appendFormat:@"  修复后   : %@\n", now.path ?: @"nil"];
    NSUserDefaults *g = [[NSUserDefaults alloc] initWithSuiteName:TTV_GROUP_ID];
    [s appendFormat:@"  票据键数 : %lu\n", (unsigned long)[[g dictionaryRepresentation] count]];

    [s appendString:@"\n【功能层】\n"];
    NSArray *feats = @[@"防撤回", @"去广告", @"过滤"];
    for (NSString *f in feats)
        [s appendFormat:@"  %@ : %@\n", f, TTVFeatureOn(f) ? @"开" : @"关"];

    [s appendString:@"\n【登录网络日志 · 最近 40 条】\n"];
    NSArray *net = TTVNetSnapshot();
    NSUInteger from = net.count > 40 ? net.count - 40 : 0;
    if (net.count == 0) [s appendString:@"  (暂无。点登录后回来刷新)\n"];
    for (NSUInteger i = from; i < net.count; i++)
        [s appendFormat:@"%@\n", net[i]];

    [s appendString:@"\n【怎么看】\n"];
    [s appendString:@"  · 原始 nil + 修复后有路径 = 虚拟化生效\n"];
    [s appendString:@"  · 请求 ERROR -1009/-1001 = 真断网\n"];
    [s appendString:@"  · 有 200 但业务报错 = 服务端拒绝（看响应正文）\n"];
    [s appendString:@"  · 完全没有请求 = 本地就失败了\n"];

    self.tv.text = s;
}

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
    NSLog(@"[TTV] 手势已装");
}

- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    UIViewController *vc = [UIApplication sharedApplication].keyWindow.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if (!vc) return;
    TTVVC *d = [TTVVC new];
    d.modalPresentationStyle = UIModalPresentationFullScreen;
    [vc presentViewController:d animated:YES completion:nil];
}

@end

#pragma mark - 入口

__attribute__((constructor)) static void TTVInit(void) {
    @autoreleasepool {
        TTVInstallGroupFix();
        TTVInstallNetSniffer();

        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                @autoreleasepool {
                    installAntiRecall();
                    installNoSplash();
                    installKeywordFilter();
                    installClearRedDot();
                    installTrackRoom();
                    [[TTVPanel shared] install];
                }
            });
        }];
    }
}
