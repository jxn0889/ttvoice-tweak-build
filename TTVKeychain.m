//
//  TTVKeychain.m - 钥匙串授权组修正（v5，低风险版）
//
//  与 v4 的区别（v4 会让 App 启动即闪退，全部撤掉）：
//    x 不再使用 dyld __DATA,__interpose 拦截 SecItemAdd/Copy/Update/Delete
//      —— interpose 生效后 dlsym 可能返回我们自己的替换函数，SecItem 一被调用就无限递归栈溢出
//    x 不再链接 Security.framework（改 dlopen + dlsym，只用于自检，不参与业务路径）
//    x 不再编译 -Wl,-no_fixup_chains（跟 v3 那次能正常启动的编译参数保持一致）
//    x 不再隐藏 embedded.mobileprovision（返回 nil 会让签名工具自己注入的 dylib 出问题）
//
//  这一版只做一件事，全部走 objc runtime，不碰任何 C 函数：
//    把「带 accessGroup 的钥匙串查询」降级为默认组。
//    TT 用的是 SSKeychain 分支（TTSSKeychain / TTSSKeychainQuery）和 YYKeychain，
//    它们的查询字典都由 accessGroup 属性拼出来。所以只要在 setAccessGroup: 与
//    initWithIdentifier:accessGroup: 两处把组置 nil，票据就会落到
//    NW66TQS2MK.app.turnip980.snowleopard6721 这个默认组里，能正常存取。
//    同时把 TT 真正请求过的组记录下来 —— 这是判断根因的硬证据。
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <string.h>

#pragma mark - 事件缓冲

static NSMutableArray<NSString *> *gGroupAsk;
static NSMutableArray<NSString *> *gNote;
static NSLock *gLock;
static NSUInteger gHookedClasses;

static void LockInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gLock = [NSLock new]; });
}

static void KCLog(NSString *s) {
    if (!s.length) return;
    LockInit();
    [gLock lock];
    if (!gNote) gNote = [NSMutableArray array];
    [gNote addObject:s];
    while (gNote.count > 30) [gNote removeObjectAtIndex:0];
    [gLock unlock];
    NSLog(@"[TTVKC] %@", s);
}

static void GroupAsk(NSString *s) {
    LockInit();
    [gLock lock];
    if (!gGroupAsk) gGroupAsk = [NSMutableArray array];
    BOOL dup = NO;
    for (NSString *x in gGroupAsk) if ([x isEqualToString:s]) dup = YES;
    if (!dup) [gGroupAsk addObject:s];
    while (gGroupAsk.count > 10) [gGroupAsk removeObjectAtIndex:0];
    [gLock unlock];
    NSLog(@"[TTVKC] accessGroup 请求: %@", s);
}

#pragma mark - 类型编码校验（签名不对就不 hook，宁可不改也不崩）

static BOOL EncIsSetter1(NSString *enc) {   // v24@0:8@16
    if (!enc.length) return NO;
    if (![enc containsString:@":8@16"]) return NO;
    if ([enc containsString:@"@24"]) return NO;   // 有第二个对象参数，不是单参 setter
    return YES;
}

static BOOL EncIsInit2(NSString *enc) {     // @32@0:8@16@24 或 v32@0:8@16@24
    if (!enc.length) return NO;
    return [enc containsString:@":8@16@24"];
}

#pragma mark - 找出「自己实现了该 selector」的所有类（不含继承来的）

typedef void (*HookApply)(Class c, SEL sel, IMP orig);

static NSUInteger EnumDefiningClasses(SEL sel, HookApply apply) {
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return 0;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)(n + 1));
    if (!list) return 0;
    n = objc_getClassList(list, n);
    NSUInteger hit = 0;
    for (int i = 0; i < n; i++) {
        Class c = list[i];
        unsigned int cnt = 0;
        Method *ms = class_copyMethodList(c, &cnt);
        if (!ms) continue;
        for (unsigned int j = 0; j < cnt; j++) {
            if (method_getName(ms[j]) == sel) {
                IMP orig = method_getImplementation(ms[j]);
                apply(c, sel, orig);
                hit++;
                break;
            }
        }
        free(ms);
    }
    free(list);
    return hit;
}

#pragma mark - 替换实现
//
//  致命细节（v5 闪退的原因，务必不要再犯）：
//  不能用「一个全局变量存 orig IMP」然后去 hook 多个类。
//  setAccessGroup: 在 TTSSKeychainQuery / DVSSKeychainQuery / YYKeychainItem /
//  SEAKeyChainItemWrapper 等好几个类里各有各的实现，全局变量会被后一个类覆盖，
//  前一个类的实例就会跳到别人的实现上执行 —— 实例变量布局不匹配，直接崩。
//  正确做法：每个类用自己的 block 捕获自己的 orig，互不干扰。

static BOOL ClassNameLooksKeychain(Class c) {
    const char *n = class_getName(c);
    if (!n) return NO;
    NSString *s = [[NSString stringWithUTF8String:n] lowercaseString];
    return [s containsString:@"keychain"];
}

static void ApplySetter(Class c, SEL sel, IMP orig) {
    if (!ClassNameLooksKeychain(c)) return;     // 只碰钥匙串相关类，避免误伤
    Method m = class_getInstanceMethod(c, sel);
    if (!m) return;
    NSString *enc = [NSString stringWithUTF8String:method_getTypeEncoding(m)];
    if (!EncIsSetter1(enc)) return;

    IMP repl = imp_implementationWithBlock(^(id self, id group) {
        NSString *g = [group isKindOfClass:[NSString class]] ? (NSString *)group : nil;
        if (g.length) {
            GroupAsk([NSString stringWithFormat:@"%@ setAccessGroup:%@ → nil",
                      NSStringFromClass([self class]), g]);
        }
        ((void (*)(id, SEL, id))orig)(self, sel, nil);
    });
    method_setImplementation(m, repl);
    gHookedClasses++;
    KCLog([NSString stringWithFormat:@"  hook -[%s setAccessGroup:]", class_getName(c)]);
}

static void ApplyInit2(Class c, SEL sel, IMP orig) {
    if (!ClassNameLooksKeychain(c)) return;     // 只碰钥匙串相关类
    Method m = class_getInstanceMethod(c, sel);
    if (!m) return;
    NSString *enc = [NSString stringWithUTF8String:method_getTypeEncoding(m)];
    if (!EncIsInit2(enc)) return;

    IMP repl = imp_implementationWithBlock(^(id self, id a, id group) {
        NSString *g = [group isKindOfClass:[NSString class]] ? (NSString *)group : nil;
        if (g.length) {
            GroupAsk([NSString stringWithFormat:@"%@ initWithIdentifier:accessGroup:%@ → nil",
                      NSStringFromClass([self class]), g]);
        }
        return ((id (*)(id, SEL, id, id))orig)(self, sel, a, nil);
    });
    method_setImplementation(m, repl);
    gHookedClasses++;
    KCLog([NSString stringWithFormat:@"  hook -[%s initWithIdentifier:accessGroup:]", class_getName(c)]);
}

#pragma mark - 安装

static void InstallGroupNeutralizer(void) {
    @try {
        NSUInteger a = EnumDefiningClasses(@selector(setAccessGroup:), ApplySetter);
        NSUInteger b = EnumDefiningClasses(NSSelectorFromString(@"initWithIdentifier:accessGroup:"), ApplyInit2);
        KCLog([NSString stringWithFormat:@"accessGroup 修正已装 setAccessGroup:=%lu init2=%lu",
               (unsigned long)a, (unsigned long)b]);
    } @catch (NSException *e) {
        KCLog([NSString stringWithFormat:@"安装异常 %@", e.reason]);
    }
}

#pragma mark - 钥匙串自检（直接调 dlsym 拿到的真函数，不经过 interpose）

typedef OSStatus (*FnRetain)(CFDictionaryRef, CFTypeRef *);
typedef OSStatus (*FnOne)(CFDictionaryRef);

static FnRetain pAdd, pCopy;
static FnOne pDelete;

static void ResolveSecItem(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW);
        if (!h) return;
        pAdd    = (FnRetain)dlsym(h, "SecItemAdd");
        pCopy   = (FnRetain)dlsym(h, "SecItemCopyMatching");
        pDelete = (FnOne)dlsym(h, "SecItemDelete");
    });
}

static NSString *StName(OSStatus st) {
    if (st == 0) return @"OK(0)";
    if (st == -34018) return @"-34018 该组无授权";
    if (st == -25300) return @"-25300 未找到";
    if (st == -25299) return @"-25299 已存在";
    if (st == -25308) return @"-25308 暂不可交互";
    return [NSString stringWithFormat:@"%d", (int)st];
}

// 不链接 Security.framework，所以 kSec* 常量要自己写。
// 这些键名是 Security 框架的 ABI 常量字面量，十几年没变过。
static NSString *const kC  = @"class";
static NSString *const kGP = @"genp";
static NSString *const kS  = @"svce";
static NSString *const kA  = @"acct";
static NSString *const kG  = @"agrp";
static NSString *const kV  = @"v_Data";
static NSString *const kP  = @"pdmn";
static NSString *const kPU = @"ck";        // kSecAttrAccessibleAfterFirstUnlock
static NSString *const kR  = @"r_Data";
static NSString *const kML = @"m_Limit";
static NSString *const kM1 = @"m_LimitOne";

static NSString *SelfTest(NSString *group) {
    ResolveSecItem();
    if (!pAdd || !pCopy || !pDelete) return @"符号不可用";
    NSMutableDictionary *q = [NSMutableDictionary dictionary];
    q[kC] = kGP;
    q[kS] = @"com.ttvoice.tweak.selftest";
    q[kA] = @"probe";
    if (group.length) q[kG] = group;

    pDelete((__bridge CFDictionaryRef)q);

    NSMutableDictionary *a = [q mutableCopy];
    a[kV] = [@"x" dataUsingEncoding:NSUTF8StringEncoding];
    a[kP] = kPU;
    OSStatus stAdd = pAdd((__bridge CFDictionaryRef)a, NULL);

    NSMutableDictionary *rq = [q mutableCopy];
    rq[kR] = @YES;
    rq[kML] = kM1;
    CFTypeRef out = NULL;
    OSStatus stCopy = (stAdd == 0) ? pCopy((__bridge CFDictionaryRef)rq, &out) : -1;
    if (out) CFRelease(out);

    pDelete((__bridge CFDictionaryRef)q);
    return [NSString stringWithFormat:@"add=%@ copy=%@", StName(stAdd),
            stAdd == 0 ? StName(stCopy) : @"(未测)"];
}

#pragma mark - 连通性探测

static NSMutableDictionary<NSString *, NSString *> *gProbe;
static NSUInteger gProbeStarted;

static void ProbeHost(NSString *host) {
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://%@/", host]];
    if (!url) return;
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url];
    r.timeoutInterval = 8;
    NSURLSessionDataTask *t = [[NSURLSession sharedSession]
        dataTaskWithRequest:r
          completionHandler:^(NSData *d, NSURLResponse *resp, NSError *e) {
        NSString *v = e ? [NSString stringWithFormat:@"ERR %@ %ld", e.domain, (long)e.code]
                        : [NSString stringWithFormat:@"HTTP %ld",
                           (long)((NSHTTPURLResponse *)resp).statusCode];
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
    for (NSString *h in @[@"api.52tt.com", @"node.52tt.com", @"anno.52tt.com"])
        ProbeHost(h);
}

#pragma mark - 报告

static NSString *KCReport(void) {
    NSMutableString *s = [NSMutableString string];
    NSArray *ask, *note;
    NSDictionary *pb;
    LockInit();
    [gLock lock];
    ask = [gGroupAsk copy] ?: @[];
    note = [gNote copy] ?: @[];
    pb = [gProbe copy] ?: @{};
    [gLock unlock];

    [s appendString:@"\n\n【钥匙串自检 · 本机】\n"];
    [s appendFormat:@"  默认组(不带 agrp)  : %@\n", SelfTest(nil)];
    [s appendFormat:@"  KS98J4RYQ2.com.yiyou.tt : %@\n", SelfTest(@"KS98J4RYQ2.com.yiyou.tt")];
    [s appendFormat:@"  NW66TQS2MK.app.turnip980.snowleopard6721 : %@\n",
        SelfTest(@"NW66TQS2MK.app.turnip980.snowleopard6721")];

    [s appendString:@"\n【TT 请求过的 accessGroup】\n"];
    if (!ask.count) [s appendString:@"  (暂无。点一次登录再刷新)\n"];
    for (NSString *x in ask) [s appendFormat:@"  %@\n", x];

    [s appendString:@"\n【模块动作】\n"];
    [s appendFormat:@"  已改写的类数 : %lu\n", (unsigned long)gHookedClasses];
    for (NSString *x in note) [s appendFormat:@"  %@\n", x];

    [s appendString:@"\n【连通性】\n"];
    if (!pb.count) [s appendString:@"  探测中…\n"];
    else for (NSString *k in pb) [s appendFormat:@"  %@ = %@\n", k, pb[k]];

    [s appendString:@"\n【怎么看】\n"];
    [s appendString:@"  · 默认组 add=OK，KS98J4RYQ2 组 add=-34018 → 证书无原厂钥匙串组，已自动降级\n"];
    [s appendString:@"  · TT 请求组里出现 group.guildrealtimevoice.tt.com → App Group 也在用钥匙串\n"];
    [s appendString:@"  · 降级后仍登录失败 → 换真开发者账号自建 App ID 才是终点\n"];
    return s;
}

#pragma mark - 挂到主模块面板尾部

static void (*o_refresh)(id, SEL);

static void HRefresh(id self, SEL _cmd) {
    if (o_refresh) o_refresh(self, _cmd);
    @try {
        id tv = [self valueForKey:@"tv"];
        if ([tv isKindOfClass:[UITextView class]]) {
            UITextView *t = (UITextView *)tv;
            t.text = [t.text stringByAppendingString:KCReport()];
        }
    } @catch (__unused NSException *e) {}
}

static BOOL InstallPanelHook(void) {
    Class c = NSClassFromString(@"TTVVC");
    if (!c) return NO;
    Method m = class_getInstanceMethod(c, @selector(doRefresh));
    if (!m) return NO;
    o_refresh = (void (*)(id, SEL))method_getImplementation(m);
    method_setImplementation(m, (IMP)HRefresh);
    return YES;
}

static void RetryPanelHook(int left) {
    if (InstallPanelHook()) return;
    if (left <= 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ RetryPanelHook(left - 1); });
}

#pragma mark - 入口

__attribute__((constructor)) static void TTVKCInit(void) {
    @autoreleasepool {
        // 启动路径只做最小动作：不 dlopen、不读文件、不发请求。
        // dlopen Security 推迟到打开面板做自检时（SelfTest 内部会调 ResolveSecItem）。
        @try {
            InstallGroupNeutralizer();
            RetryPanelHook(20);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ StartProbes(); });
        } @catch (NSException *e) {
            KCLog([NSString stringWithFormat:@"初始化异常 %@", e.reason]);
        }
        NSLog(@"[TTVKC] 模块已装（v5.1 每类独立 orig，仅 keychain 类）");
    }
}
