//
//  TTVKeychain.m — TT语音 钥匙串授权修复 + 重签痕迹取证（v4 附加模块）
//
//  与 TTVoiceTweak.m 编进同一个 dylib，不修改主模块任何一行。
//  做的事：
//    A. 拦截 SecItemAdd / CopyMatching / Update / Delete：
//       当返回 -34018（缺少授权，即 access group 不在描述文件里）时，
//       自动去掉 kSecAttrAccessGroup 重试一次 → 让票据落到默认组，能存住。
//       同时把 TT 实际请求的组和结果记录下来（这是判断根因的硬证据）。
//    B. 钥匙串自检：分别用「无组 / 原 TeamID 组 / 淘宝证书组」写读删一遍，
//       直接看出这张证书到底能不能用组。
//    C. 重签痕迹面：统计 embedded.mobileprovision 被询问的次数并隐藏它
//       （App Store 版本来就没有这个文件），顺带把描述文件真实授权打出来。
//    D. 记录 NSUserDefaults 的 suite 请求，看 TT 到底要哪个 App Group。
//    E. 异步探 3 个关键域名的连通性（补上主模块只记 delegate 请求、看不到响应的问题）。
//
//  面板部分用 runtime 挂到主模块的 TTVVC 上，追加在自己的报告后面。
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <Security/Security.h>
#import <dlfcn.h>
#import <string.h>

#pragma mark - 事件缓冲

static NSMutableArray<NSString *> *gKC;
static NSMutableArray<NSString *> *gSuite;
static NSLock *gLock;
static NSUInteger gKCTotal;
static NSUInteger gProfileHits;
static NSData *gProfileData;
static NSMutableDictionary<NSString *, NSString *> *gProbe;

static void LockInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gLock = [NSLock new]; });
}

static void KCLog(NSString *s) {
    if (!s.length) return;
    LockInit();
    [gLock lock];
    if (!gKC) gKC = [NSMutableArray array];
    [gKC addObject:s];
    while (gKC.count > 80) [gKC removeObjectAtIndex:0];
    [gLock unlock];
    NSLog(@"[TTVKC] %@", s);
}

static void SuiteLog(NSString *s) {
    LockInit();
    [gLock lock];
    if (!gSuite) gSuite = [NSMutableArray array];
    BOOL dup = NO;
    for (NSString *x in gSuite) if ([x isEqualToString:s]) dup = YES;
    if (!dup) [gSuite addObject:s];
    while (gSuite.count > 12) [gSuite removeObjectAtIndex:0];
    [gLock unlock];
}

#pragma mark - 状态码与描述

static NSString *StName(OSStatus st) {
    if (st == 0) return @"OK(0)";
    if (st == -34018) return @"-34018 该 access group 无授权";
    if (st == -25300) return @"-25300 未找到";
    if (st == -25299) return @"-25299 已存在";
    if (st == -25308) return @"-25308 暂不可交互";
    if (st == -1) return @"-1 (符号缺失)";
    return [NSString stringWithFormat:@"%d", (int)st];
}

static NSString *ClassDesc(CFDictionaryRef d) {
    if (!d) return @"?";
    const void *c = CFDictionaryGetValue(d, kSecClass);
    if (!c) return @"?";
    if (CFGetTypeID(c) == CFStringGetTypeID()) return [(__bridge NSString *)c description];
    return @"?";
}

static NSString *GroupDesc(CFDictionaryRef d) {
    if (!d) return @"?";
    const void *g = CFDictionaryGetValue(d, kSecAttrAccessGroup);
    if (!g) return @"(默认组)";
    if (CFGetTypeID(g) == CFStringGetTypeID()) return (__bridge NSString *)g;
    return @"(非字符串)";
}

static CFDictionaryRef StripGroup(CFDictionaryRef d) {
    if (!d) return NULL;
    CFMutableDictionaryRef m = CFDictionaryCreateMutableCopy(kCFAllocatorDefault,
                                                            CFDictionaryGetCount(d) + 1, d);
    if (!m) return NULL;
    CFDictionaryRemoveValue(m, kSecAttrAccessGroup);
    return m;      // 调用方负责 CFRelease
}

#pragma mark - 取真实函数（用框架 handle 取，避开 interpose 自我递归）

typedef OSStatus (*FnRetain)(CFDictionaryRef, CFTypeRef *);
typedef OSStatus (*FnUpdate)(CFDictionaryRef, CFDictionaryRef);
typedef OSStatus (*FnDelete)(CFDictionaryRef);

static FnRetain pAdd, pCopy;
static FnUpdate pUpdate;
static FnDelete pDelete;

static void ResolveOriginals(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/Frameworks/Security.framework/Security",
                         RTLD_NOW | RTLD_NOLOAD);
        if (!h) h = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW);
        if (!h) {
            KCLog(@"Security.framework 打开失败");
            return;
        }
        pAdd    = (FnRetain)dlsym(h, "SecItemAdd");
        pCopy   = (FnRetain)dlsym(h, "SecItemCopyMatching");
        pUpdate = (FnUpdate)dlsym(h, "SecItemUpdate");
        pDelete = (FnDelete)dlsym(h, "SecItemDelete");
        KCLog([NSString stringWithFormat:@"SecItem 符号 add=%p copy=%p", pAdd, pCopy]);
    });
}

#pragma mark - A. 三个入口

static OSStatus HAdd(CFDictionaryRef attrs, CFTypeRef *result) {
    ResolveOriginals();
    if (!pAdd) return -1;
    NSString *cls = ClassDesc(attrs), *grp = GroupDesc(attrs);
    OSStatus st = pAdd(attrs, result);
    gKCTotal++;
    if (st == -34018 || (st != 0)) {
        KCLog([NSString stringWithFormat:@"SecItemAdd class=%@ group=%@ → %@", cls, grp, StName(st)]);
    }
    if (st == -34018) {
        CFDictionaryRef s = StripGroup(attrs);
        if (s) {
            if (result) *result = NULL;
            OSStatus st2 = pAdd(s, result);
            CFRelease(s);
            KCLog([NSString stringWithFormat:@"  ↳ 去组重试 → %@", StName(st2)]);
            st = st2;
        }
    }
    return st;
}

static OSStatus HCopy(CFDictionaryRef q, CFTypeRef *result) {
    ResolveOriginals();
    if (!pCopy) return -1;
    OSStatus st = pCopy(q, result);
    gKCTotal++;
    NSString *grp = GroupDesc(q);
    if (st == -34018) {
        KCLog([NSString stringWithFormat:@"SecItemCopy class=%@ group=%@ → %@",
               ClassDesc(q), grp, StName(st)]);
        CFDictionaryRef s = StripGroup(q);
        if (s) {
            if (result) *result = NULL;
            OSStatus st2 = pCopy(s, result);
            CFRelease(s);
            KCLog([NSString stringWithFormat:@"  ↳ 去组重试 → %@", StName(st2)]);
            st = st2;
        }
    } else if (st == 0 && ![grp isEqualToString:@"(默认组)"]) {
        KCLog([NSString stringWithFormat:@"SecItemCopy class=%@ group=%@ → OK",
               ClassDesc(q), grp]);
    }
    return st;
}

static OSStatus HUpdate(CFDictionaryRef q, CFDictionaryRef attrs) {
    ResolveOriginals();
    if (!pUpdate) return -1;
    OSStatus st = pUpdate(q, attrs);
    gKCTotal++;
    if (st == -34018) {
        KCLog([NSString stringWithFormat:@"SecItemUpdate group=%@ → %@", GroupDesc(q), StName(st)]);
        CFDictionaryRef s = StripGroup(q);
        if (s) {
            OSStatus st2 = pUpdate(s, attrs);
            CFRelease(s);
            KCLog([NSString stringWithFormat:@"  ↳ 去组重试 → %@", StName(st2)]);
            st = st2;
        }
    }
    return st;
}

static OSStatus HDelete(CFDictionaryRef q) {
    ResolveOriginals();
    if (!pDelete) return -1;
    OSStatus st = pDelete(q);
    gKCTotal++;
    if (st == -34018) {
        KCLog([NSString stringWithFormat:@"SecItemDelete group=%@ → %@", GroupDesc(q), StName(st)]);
        CFDictionaryRef s = StripGroup(q);
        if (s) {
            OSStatus st2 = pDelete(s);
            CFRelease(s);
            KCLog([NSString stringWithFormat:@"  ↳ 去组重试 → %@", StName(st2)]);
            st = st2;
        }
    }
    return st;
}

// dyld 的 __interpose 段：把主程序与所有框架对 SecItem* 的调用重定向过来
#define TTV_INTERPOSE(repl, rep)                                                   \
    __attribute__((used)) static struct { const void *replacement; const void *replacee; } \
    _ttv_ip_##rep __attribute__((section("__DATA,__interpose"))) = {               \
        (const void *)(unsigned long)&repl, (const void *)(unsigned long)&rep };

TTV_INTERPOSE(HAdd, SecItemAdd)
TTV_INTERPOSE(HCopy, SecItemCopyMatching)
TTV_INTERPOSE(HUpdate, SecItemUpdate)
TTV_INTERPOSE(HDelete, SecItemDelete)

#pragma mark - B. 自检

static NSString *SelfTest(NSString *group) {
    ResolveOriginals();
    NSMutableDictionary *q = [NSMutableDictionary dictionary];
    q[(__bridge id)kSecClass] = (__bridge id)kSecClassGenericPassword;
    q[(__bridge id)kSecAttrService] = @"com.ttvoice.tweak.selftest";
    q[(__bridge id)kSecAttrAccount] = @"probe";
    if (group.length) q[(__bridge id)kSecAttrAccessGroup] = group;
    q[(__bridge id)kSecReturnData] = @YES;
    q[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;

    if (pDelete) pDelete((__bridge CFDictionaryRef)q);

    NSMutableDictionary *a = [q mutableCopy];
    [a removeObjectForKey:(__bridge id)kSecReturnData];
    [a removeObjectForKey:(__bridge id)kSecMatchLimit];
    a[(__bridge id)kSecValueData] = [@"x" dataUsingEncoding:NSUTF8StringEncoding];
    a[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlock;
    OSStatus stAdd = pAdd ? pAdd((__bridge CFDictionaryRef)a, NULL) : -1;

    OSStatus stCopy = -1;
    if (stAdd == 0 && pCopy) {
        CFTypeRef out = NULL;
        stCopy = pCopy((__bridge CFDictionaryRef)q, &out);
        if (out) CFRelease(out);
    }
    if (pDelete) pDelete((__bridge CFDictionaryRef)q);

    return [NSString stringWithFormat:@"add=%@  copy=%@",
            StName(stAdd), stAdd == 0 ? StName(stCopy) : @"(未测)"];
}

#pragma mark - C. 描述文件

static void LoadProfileEarly(void) {
    NSString *p = [[NSBundle mainBundle] pathForResource:@"embedded" ofType:@"mobileprovision"];
    if (!p) return;
    gProfileData = [NSData dataWithContentsOfFile:p];
}

static NSDictionary *ProfilePlist(void) {
    if (!gProfileData.length) return nil;
    const char *b = (const char *)gProfileData.bytes;
    NSUInteger n = gProfileData.length;
    NSUInteger start = NSNotFound, end = NSNotFound;
    for (NSUInteger i = 0; i + 8 < n; i++) {
        if (start == NSNotFound && memcmp(b + i, "<?xml", 5) == 0) start = i;
        if (start != NSNotFound && memcmp(b + i, "</plist>", 8) == 0) { end = i + 8; break; }
    }
    if (start == NSNotFound || end == NSNotFound) return nil;
    NSData *xml = [gProfileData subdataWithRange:NSMakeRange(start, end - start)];
    id plist = [NSPropertyListSerialization propertyListWithData:xml
                                                        options:NSPropertyListImmutable
                                                         format:NULL
                                                          error:NULL];
    return [plist isKindOfClass:[NSDictionary class]] ? plist : nil;
}

static NSString *ProfileSummary(void) {
    NSMutableString *s = [NSMutableString string];
    NSDictionary *pl = ProfilePlist();
    if (!pl) {
        [s appendString:@"  (读不到描述文件，或用全能签签后已剥离)\n"];
        return s;
    }
    [s appendFormat:@"  名称   : %@\n", pl[@"Name"] ?: @"-"];
    [s appendFormat:@"  TeamID : %@\n", pl[@"TeamIdentifier"] ?: @"-"];
    NSDate *exp = pl[@"ExpirationDate"];
    [s appendFormat:@"  到期   : %@\n", exp ? [exp description] : @"-"];
    NSDictionary *ent = pl[@"Entitlements"];
    if ([ent isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in @[@"application-identifier",
                              @"com.apple.developer.team-identifier",
                              @"keychain-access-groups",
                              @"com.apple.security.application-groups",
                              @"aps-environment",
                              @"com.apple.developer.networking.wifi-info",
                              @"com.apple.developer.associated-domains"]) {
            id v = ent[k];
            [s appendFormat:@"    %@ = %@\n", k, v ?: @"(无)"];
        }
    }
    return s;
}

// 对 embedded.mobileprovision 的询问：统计 + 返回 nil（冒充 App Store 版）
static NSString *(*o_pfr2)(id, SEL, NSString *, NSString *);
static NSString *HPFR2(id self, SEL _cmd, NSString *name, NSString *ext) {
    if ([name isEqualToString:@"embedded"] && [ext isEqualToString:@"mobileprovision"]) {
        gProfileHits++;
        return nil;
    }
    return o_pfr2 ? o_pfr2(self, _cmd, name, ext) : nil;
}

static NSString *(*o_pfr3)(id, SEL, NSString *, NSString *, NSString *);
static NSString *HPFR3(id self, SEL _cmd, NSString *name, NSString *ext, NSString *dir) {
    if ([name isEqualToString:@"embedded"] && [ext isEqualToString:@"mobileprovision"]) {
        gProfileHits++;
        return nil;
    }
    return o_pfr3 ? o_pfr3(self, _cmd, name, ext, dir) : nil;
}

static NSURL *(*o_urlr)(id, SEL, NSString *, NSString *);
static NSURL *HURLR(id self, SEL _cmd, NSString *name, NSString *ext) {
    if ([name isEqualToString:@"embedded"] && [ext isEqualToString:@"mobileprovision"]) {
        gProfileHits++;
        return nil;
    }
    return o_urlr ? o_urlr(self, _cmd, name, ext) : nil;
}

static BOOL (*o_fex)(id, SEL, NSString *);
static BOOL HFEX(id self, SEL _cmd, NSString *path) {
    if ([path hasSuffix:@"embedded.mobileprovision"]) { gProfileHits++; return NO; }
    return o_fex ? o_fex(self, _cmd, path) : NO;
}

static id (*o_suite)(id, SEL, NSString *);
static id HSuite(id self, SEL _cmd, NSString *name) {
    if (name.length) SuiteLog(name);
    return o_suite ? o_suite(self, _cmd, name) : nil;
}

#pragma mark - E. 连通性探测

static NSUInteger gProbeStarted;

static void ProbeHost(NSString *host) {
    NSString *u = [NSString stringWithFormat:@"https://%@/", host];
    NSURL *url = [NSURL URLWithString:u];
    if (!url) return;
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url];
    r.timeoutInterval = 8;
    r.HTTPMethod = @"GET";
    NSURLSessionDataTask *t = [[NSURLSession sharedSession]
        dataTaskWithRequest:r
          completionHandler:^(NSData *d, NSURLResponse *resp, NSError *e) {
        NSString *v;
        if (e) v = [NSString stringWithFormat:@"ERR %@ %ld", e.domain, (long)e.code];
        else v = [NSString stringWithFormat:@"HTTP %ld / %luB",
                  (long)((NSHTTPURLResponse *)resp).statusCode, (unsigned long)d.length];
        LockInit();
        [gLock lock];
        if (!gProbe) gProbe = [NSMutableDictionary dictionary];
        gProbe[host] = v;
        [gLock unlock];
    }];
    [t resume];
}

static void StartProbes(void) {
    if (gProbeStarted++) return;
    for (NSString *h in @[@"api.52tt.com", @"node.52tt.com", @"anno.52tt.com",
                          @"config2.cmpassport.com"])
        ProbeHost(h);
}

#pragma mark - 报告

static NSString *KCReport(void) {
    NSMutableString *s = [NSMutableString string];
    NSArray *kc, *su;
    NSUInteger total = gKCTotal, hits = gProfileHits;
    NSDictionary *pb;
    LockInit();
    [gLock lock];
    kc = [gKC copy] ?: @[];
    su = [gSuite copy] ?: @[];
    pb = [gProbe copy] ?: @{};
    [gLock unlock];

    [s appendString:@"\n\n【钥匙串自检 · 现在这台设备】\n"];
    [s appendFormat:@"  默认组(不带 agrp)  : %@\n", SelfTest(nil)];
    [s appendFormat:@"  KS98J4RYQ2.com.yiyou.tt         : %@\n",
        SelfTest(@"KS98J4RYQ2.com.yiyou.tt")];
    [s appendFormat:@"  NW66TQS2MK.app.turnip980.snowleopard6721 : %@\n",
        SelfTest(@"NW66TQS2MK.app.turnip980.snowleopard6721")];

    [s appendString:@"\n【钥匙串 · TT 实际调用】\n"];
    [s appendFormat:@"  累计 %lu 次（只记异常与带组成功）\n", (unsigned long)total];
    if (!kc.count) [s appendString:@"  (TT 还没碰钥匙串，先登录一次再刷新)\n"];
    NSUInteger from = kc.count > 22 ? kc.count - 22 : 0;
    for (NSUInteger i = from; i < kc.count; i++) [s appendFormat:@"  %@\n", kc[i]];

    [s appendString:@"\n【重签痕迹面】\n"];
    [s appendFormat:@"  embedded.mobileprovision 被询问 %lu 次（已隐藏 → 返回 nil）\n",
        (unsigned long)hits];
    [s appendString:ProfileSummary()];

    [s appendString:@"\n【App Group 请求】\n"];
    if (!su.count) [s appendString:@"  (无)\n"];
    for (NSString *x in su) [s appendFormat:@"  %@\n", x];

    [s appendFormat:@"\n【推送】aps 注册 = %@\n",
        [UIApplication sharedApplication].isRegisteredForRemoteNotifications ? @"YES" : @"NO"];

    [s appendString:@"\n【连通性探测（刚发出，刷新一次看结果）】\n"];
    if (!pb.count) {
        [s appendString:@"  探测中…\n"];
    } else {
        for (NSString *k in pb) [s appendFormat:@"  %-24s %@\n", k.UTF8String, pb[k]];
    }

    [s appendString:@"\n【这一版要看的】\n"];
    [s appendString:@"  · 「默认组 add=OK」而「KS98J4RYQ2 组 add=-34018」\n"];
    [s appendString:@"    → 证书没给原 TeamID 的钥匙串组，插件已自动降级去组重试\n"];
    [s appendString:@"  · TT 实际调用里出现 -34018 且下一行是 OK → 降级生效\n"];
    [s appendString:@"  · 若 aps 注册 = NO 且没人碰钥匙串 → 失败在更上层（签名/风控）\n"];
    return s;
}

#pragma mark - 面板挂载

static void (*o_refresh)(id, SEL);
static void HRefresh(id self, SEL _cmd) {
    if (o_refresh) o_refresh(self, _cmd);
    @try {
        id tv = [self valueForKey:@"tv"];
        if ([tv isKindOfClass:[UITextView class]]) {
            NSString *add = KCReport();
            ((UITextView *)tv).text = [((UITextView *)tv).text stringByAppendingString:add];
        }
    } @catch (NSException *e) {
        NSLog(@"[TTVKC] 面板追加异常 %@", e);
    }
}

static BOOL InstallPanelHook(void) {
    Class c = NSClassFromString(@"TTVVC");
    if (!c) return NO;
    Method m = class_getInstanceMethod(c, NSSelectorFromString(@"doRefresh"));
    if (!m) return NO;
    o_refresh = (void (*)(id, SEL))method_getImplementation(m);
    method_setImplementation(m, (IMP)HRefresh);
    KCLog(@"面板挂载成功");
    return YES;
}

static void RetryPanelHook(int left) {
    if (InstallPanelHook()) return;
    if (left <= 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ RetryPanelHook(left - 1); });
}

#pragma mark - 安装

__attribute__((constructor)) static void TTVKCInit(void) {
    @autoreleasepool {
        LoadProfileEarly();          // 必须最先，之后就要隐藏它了
        ResolveOriginals();

        Class b = [NSBundle class];
        Method m1 = class_getInstanceMethod(b, @selector(pathForResource:ofType:));
        if (m1) {
            o_pfr2 = (NSString *(*)(id, SEL, NSString *, NSString *))method_getImplementation(m1);
            method_setImplementation(m1, (IMP)HPFR2);
        }
        Method m2 = class_getInstanceMethod(b, @selector(pathForResource:ofType:inDirectory:));
        if (m2) {
            o_pfr3 = (NSString *(*)(id, SEL, NSString *, NSString *, NSString *))method_getImplementation(m2);
            method_setImplementation(m2, (IMP)HPFR3);
        }
        Method m3 = class_getInstanceMethod(b, @selector(URLForResource:withExtension:));
        if (m3) {
            o_urlr = (NSURL *(*)(id, SEL, NSString *, NSString *))method_getImplementation(m3);
            method_setImplementation(m3, (IMP)HURLR);
        }
        Method m4 = class_getInstanceMethod([NSFileManager class], @selector(fileExistsAtPath:));
        if (m4) {
            o_fex = (BOOL (*)(id, SEL, NSString *))method_getImplementation(m4);
            method_setImplementation(m4, (IMP)HFEX);
        }
        Method m5 = class_getInstanceMethod([NSUserDefaults class], @selector(initWithSuiteName:));
        if (m5) {
            o_suite = (id (*)(id, SEL, NSString *))method_getImplementation(m5);
            method_setImplementation(m5, (IMP)HSuite);
        }

        RetryPanelHook(20);

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ StartProbes(); });
        NSLog(@"[TTVKC] 钥匙串模块已装 profile=%luB", (unsigned long)gProfileData.length);
    }
}
