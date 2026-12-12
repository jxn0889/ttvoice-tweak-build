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
#include <stdarg.h>
#import <sys/socket.h>
#import <sys/select.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <netdb.h>
#import <fcntl.h>
#import <errno.h>
#import <math.h>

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

#pragma mark - 统一时间线日志（v8）
//
//  目的：把登录失败的整条链路按时间串起来，任何一环都能单独看出来。
//  分类：连接 / 地址 / HTTP / 弹窗 / 钥匙串 / 端口

static NSMutableArray<NSString *> *gTimeline;   // 全部事件（带 T+ 时间戳）
static NSMutableArray<NSString *> *gAddrCfg;    // 服务端地址/代理配置的每一次写入
static NSMutableArray<NSString *> *gHang;       // HTTP 请求挂住 >8s
static NSMutableArray<NSString *> *gAlert;      // 错误弹窗 / toast 文案 + 调用栈
static NSMutableDictionary<NSString *, NSString *> *gDNS;  // 域名 → 解析结果
static NSMutableArray<NSString *> *gDialHosts;  // 拨号过的域名（去重，供 DNS 复测）
static NSMutableArray<NSString *> *gErrKey;     // 报错时用到的本地化 key + 调用栈
static NSMutableArray<NSString *> *gResp;       // 52tt 接口的响应正文 / 状态码
static CFAbsoluteTime gT0;

static NSString *TS(void) {
    if (gT0 <= 0) return @"T+??";
    return [NSString stringWithFormat:@"T+%07.3f", CFAbsoluteTimeGetCurrent() - gT0];
}

static void Ev(NSString *cat, NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    if (!body) return;
    NSString *line = [NSString stringWithFormat:@"%@ [%@] %@", TS(), cat, body];
    LockInit();
    [gLock lock];
    if (!gTimeline) gTimeline = [NSMutableArray array];
    [gTimeline addObject:line];
    while (gTimeline.count > 200) [gTimeline removeObjectAtIndex:0];
    [gLock unlock];
    NSLog(@"[TTV] %@", line);
}

static void AddTo(NSMutableArray * __strong *arr, NSUInteger cap, NSString *s) {
    if (!s.length) return;
    LockInit();
    [gLock lock];
    if (!*arr) *arr = [NSMutableArray array];
    [*arr addObject:[NSString stringWithFormat:@"%@ %@", TS(), s]];
    while ((*arr).count > cap) [*arr removeObjectAtIndex:0];
    [gLock unlock];
}

static void AddAddr(NSString *s)  { AddTo(&gAddrCfg, 40, s);  Ev(@"地址", @"%@", s); }
static void AddHang(NSString *s)  { AddTo(&gHang, 20, s);     Ev(@"HTTP", @"%@", s); }
static void AddAlert(NSString *s) { AddTo(&gAlert, 12, s);    Ev(@"弹窗", @"%@", s); }
static void AddErrKey(NSString *s) { AddTo(&gErrKey, 12, s); Ev(@"错误文案", @"%@", s); }
static void AddResp(NSString *s)  { AddTo(&gResp, 24, s);     Ev(@"接口", @"%@", s); }

#pragma mark - 判定

static BOOL ClassNameLooksKeychain(Class c) {
    const char *n = class_getName(c);
    if (!n) return NO;
    NSString *s = [[NSString stringWithUTF8String:n] lowercaseString];
    return [s containsString:@"keychain"];
}

static BOOL SelLooksAccessGroup(SEL sel) {
    NSString *s = [NSStringFromSelector(sel) lowercaseString];
    if (![s containsString:@"accessgroup"]) return NO;
    // 最后一个参数是 error 的不碰（那是 NSError**，置 nil 会改动语义）
    if ([s hasSuffix:@"error"]) return NO;
    return YES;
}

#pragma mark - 日志

static void NoteGroup(id self, SEL sel, id group) {
    NSString *g = [group isKindOfClass:[NSString class]] ? (NSString *)group : nil;
    if (!g.length) return;
    GroupAsk([NSString stringWithFormat:@"%@ %@ → %@ → 置 nil",
              NSStringFromClass([self class]), NSStringFromSelector(sel), g]);
}

#pragma mark - 替换实现（每个方法各自捕获自己的 orig，互不干扰）
//
//  致命细节：绝不能用「一个全局变量存 orig IMP」去 hook 多个类/多个方法。
//  后一次 hook 会覆盖全局变量，前面的方法调用时就会跳进别人的实现 ——
//  参数个数和实例变量布局都不匹配，直接崩。
//  这里每个 IMP 都是独立的 block，orig 与 sel 各自捕获。

static IMP MakeRepl(IMP orig, SEL sel, NSUInteger argc, char rt) {
    if (rt == '@') {
        switch (argc) {
        case 1:
            return imp_implementationWithBlock(^(id s, id a) {
                NoteGroup(s, sel, a);
                return ((id (*)(id, SEL, id))orig)(s, sel, nil);
            });
        case 2:
            return imp_implementationWithBlock(^(id s, id a, id b) {
                NoteGroup(s, sel, b);
                return ((id (*)(id, SEL, id, id))orig)(s, sel, a, nil);
            });
        case 3:
            return imp_implementationWithBlock(^(id s, id a, id b, id c) {
                NoteGroup(s, sel, c);
                return ((id (*)(id, SEL, id, id, id))orig)(s, sel, a, b, nil);
            });
        case 4:
            return imp_implementationWithBlock(^(id s, id a, id b, id c, id d) {
                NoteGroup(s, sel, d);
                return ((id (*)(id, SEL, id, id, id, id))orig)(s, sel, a, b, c, nil);
            });
        }
    } else if (rt == 'v') {
        switch (argc) {
        case 1:
            return imp_implementationWithBlock(^(id s, id a) {
                NoteGroup(s, sel, a);
                ((void (*)(id, SEL, id))orig)(s, sel, nil);
            });
        case 2:
            return imp_implementationWithBlock(^(id s, id a, id b) {
                NoteGroup(s, sel, b);
                ((void (*)(id, SEL, id, id))orig)(s, sel, a, nil);
            });
        case 3:
            return imp_implementationWithBlock(^(id s, id a, id b, id c) {
                NoteGroup(s, sel, c);
                ((void (*)(id, SEL, id, id, id))orig)(s, sel, a, b, nil);
            });
        case 4:
            return imp_implementationWithBlock(^(id s, id a, id b, id c, id d) {
                NoteGroup(s, sel, d);
                ((void (*)(id, SEL, id, id, id, id))orig)(s, sel, a, b, c, nil);
            });
        }
    } else if (rt == 'c' || rt == 'B') {
        switch (argc) {
        case 1:
            return imp_implementationWithBlock(^(id s, id a) {
                NoteGroup(s, sel, a);
                return ((BOOL (*)(id, SEL, id))orig)(s, sel, nil);
            });
        case 2:
            return imp_implementationWithBlock(^(id s, id a, id b) {
                NoteGroup(s, sel, b);
                return ((BOOL (*)(id, SEL, id, id))orig)(s, sel, a, nil);
            });
        case 3:
            return imp_implementationWithBlock(^(id s, id a, id b, id c) {
                NoteGroup(s, sel, c);
                return ((BOOL (*)(id, SEL, id, id, id))orig)(s, sel, a, b, nil);
            });
        case 4:
            return imp_implementationWithBlock(^(id s, id a, id b, id c, id d) {
                NoteGroup(s, sel, d);
                return ((BOOL (*)(id, SEL, id, id, id, id))orig)(s, sel, a, b, c, nil);
            });
        }
    }
    return NULL;
}

// 扫描一个类（实例方法或类方法）里所有「带 accessGroup 参数」的方法
static NSUInteger HookOneList(Class c, BOOL isClassMethod) {
    Class holder = isClassMethod ? object_getClass(c) : c;
    if (!holder) return 0;
    if (isClassMethod && !class_isMetaClass(holder)) return 0;
    unsigned int cnt = 0;
    Method *ms = class_copyMethodList(holder, &cnt);
    if (!ms) return 0;

    NSUInteger n = 0;
    for (unsigned int i = 0; i < cnt; i++) {
        SEL sel = method_getName(ms[i]);
        if (!SelLooksAccessGroup(sel)) continue;

        NSMethodSignature *sig = isClassMethod ? [c methodSignatureForSelector:sel]
                                               : [c instanceMethodSignatureForSelector:sel];
        if (!sig) continue;
        NSUInteger total = sig.numberOfArguments;
        if (total < 3 || total > 6) continue;      // 对象参数 1..4 个
        BOOL allObj = YES;
        for (NSUInteger k = 2; k < total; k++) {
            if ([sig getArgumentTypeAtIndex:k][0] != '@') { allObj = NO; break; }
        }
        if (!allObj) continue;
        const char *rt = sig.methodReturnType;
        if (!rt) continue;

        IMP orig = method_getImplementation(ms[i]);
        IMP repl = MakeRepl(orig, sel, total - 2, rt[0]);
        if (!repl) continue;
        method_setImplementation(ms[i], repl);
        n++;
        KCLog([NSString stringWithFormat:@"  hook %c[%s %@] 参数 %lu 个 返回 %c",
               isClassMethod ? '+' : '-', class_getName(c),
               NSStringFromSelector(sel), (unsigned long)(total - 2), rt[0]]);
    }
    free(ms);
    return n;
}

#pragma mark - 安装

static void InstallGroupNeutralizer(void) {
    @try {
        int n = objc_getClassList(NULL, 0);
        if (n <= 0) return;
        Class *list = (Class *)malloc(sizeof(Class) * (size_t)(n + 1));
        if (!list) return;
        n = objc_getClassList(list, n);

        NSUInteger total = 0;
        for (int i = 0; i < n; i++) {
            Class c = list[i];
            if (!ClassNameLooksKeychain(c)) continue;
            total += HookOneList(c, NO);
            total += HookOneList(c, YES);
        }
        free(list);
        gHookedClasses = total;
        KCLog([NSString stringWithFormat:@"accessGroup 参数修正已装，共改写 %lu 个方法",
               (unsigned long)total]);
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

#pragma mark - 长连接探针（v7）
//
//  静态分析结论（对 6.65.3 解密二进制）：
//    · 登录不走 HTTPS —— 2452 个 RPC 方法里没有 Login/Auth，NSURLProtocol 永远抓不到
//    · TT 自建长连接：字符串 "connection didConnectToHost %@ port %d"、
//      "didReceiveData cmd %d seq %d streamId %d requestLength %lu"、JCE 服务地址模型
//      (ip / port / isTest / dbid / priority)，客户端为 GCDAsyncSocket
//    · "网络不可用" = 本地化键 err_def_network，即长连接没连上或握手无响应
//
//  所以这一段只做「记录」，一个字节都不改：拨号目标 host:port、成功/断开事件、
//  以及候选端口的原始 TCP 可达性。目标只有一个 —— 把 -100005 定位到具体环节。

static NSMutableArray<NSString *> *gConn;

static void ConnLog(NSString *s) {
    if (!s.length) return;
    LockInit();
    [gLock lock];
    if (!gConn) gConn = [NSMutableArray array];
    [gConn addObject:s];
    while (gConn.count > 20) [gConn removeObjectAtIndex:0];
    [gLock unlock];
    NSLog(@"[TTVKC-conn] %@", s);
    Ev(@"连接", @"%@", s);
}

// ---- 1. GCDAsyncSocket 拨号 ----

// ---- 已知下线地址：快速失败 ----
//
//  实测（与你的网络无关，电脑上同样结果）：
//    lvs.52tt.com      公网 DNS 已 NXDOMAIN
//    121.36.98.27      全端口 30s 超时
//    140.143.219.228   全端口 30s 超时
//  这 3 个地址是写死在包里的兜底池。原来每个地址 × 每个端口要等 30s，
//  一轮走完要 7 分钟以上，App 根本等不到「去服务端要新地址」那一步。
//  这里把它们压到 0.5s，让 App 立刻走完死池 → 看它到底会不会要新地址。

static const char *kDeadHosts[] = {"lvs.52tt.com", "121.36.98.27", "140.143.219.228"};
static NSInteger gFastFailCount = 0;

static BOOL IsKnownDeadHost(NSString *h) {
    if (!h.length) return NO;
    const char *c = h.lowercaseString.UTF8String;
    if (!c) return NO;
    for (size_t i = 0; i < sizeof(kDeadHosts) / sizeof(kDeadHosts[0]); i++)
        if (strcmp(c, kDeadHosts[i]) == 0) return YES;
    return NO;
}

typedef BOOL (*FnConnTO)(id, SEL, NSString *, uint16_t, double, NSError **);
typedef BOOL (*FnConn2)(id, SEL, NSString *, uint16_t, NSError **);
static FnConnTO oConnTO;
static FnConn2  oConnErr;

static void NoteDialHost(NSString *host) {
    if (!host.length) return;
    LockInit();
    [gLock lock];
    if (!gDialHosts) gDialHosts = [NSMutableArray array];
    if (![gDialHosts containsObject:host]) {
        [gDialHosts addObject:host];
        while (gDialHosts.count > 12) [gDialHosts removeObjectAtIndex:0];
    }
    [gLock unlock];
}

static BOOL HConnTO(id self, SEL _cmd, NSString *host, uint16_t port, double t, NSError **err) {
    double useT = t;
    if (IsKnownDeadHost(host) && gFastFailCount < 80) {
        useT = 0.5;
        gFastFailCount++;
        ConnLog([NSString stringWithFormat:@"拨号 %@:%u  原超时=%.1fs → 强制 0.5s 快速失败（已知下线地址 第 %ld 次）",
                 host, (unsigned)port, t, (long)gFastFailCount]);
    } else {
        ConnLog([NSString stringWithFormat:@"拨号 %@:%u  timeout=%.1fs", host, (unsigned)port, t]);
    }
    NoteDialHost(host);
    BOOL ok = oConnTO ? oConnTO(self, _cmd, host, port, useT, err) : NO;
    if (err && *err) ConnLog([NSString stringWithFormat:@"  └ 发起失败: %@",
                              (*err).localizedDescription]);
    else if (!ok) ConnLog(@"  └ 发起失败(无 error)");
    return ok;
}

static BOOL HConnErr(id self, SEL _cmd, NSString *host, uint16_t port, NSError **err) {
    if (IsKnownDeadHost(host))
        ConnLog([NSString stringWithFormat:@"拨号 %@:%u  ← 已知下线地址（本接口无法改超时，仍需等默认超时）",
                 host, (unsigned)port]);
    else
        ConnLog([NSString stringWithFormat:@"拨号 %@:%u", host, (unsigned)port]);
    NoteDialHost(host);
    BOOL ok = oConnErr ? oConnErr(self, _cmd, host, port, err) : NO;
    if (err && *err) ConnLog([NSString stringWithFormat:@"  └ 发起失败: %@",
                              (*err).localizedDescription]);
    return ok;
}

static BOOL InstallSocketHooks(void) {
    Class c = NSClassFromString(@"GCDAsyncSocket");
    if (!c) return NO;
    Method m1 = class_getInstanceMethod(c, @selector(connectToHost:onPort:withTimeout:error:));
    if (m1 && !oConnTO) {
        oConnTO = (FnConnTO)method_getImplementation(m1);
        method_setImplementation(m1, (IMP)HConnTO);
        ConnLog(@"hook -[GCDAsyncSocket connectToHost:onPort:withTimeout:error:]");
    }
    Method m2 = class_getInstanceMethod(c, @selector(connectToHost:onPort:error:));
    if (m2 && !oConnErr) {
        oConnErr = (FnConn2)method_getImplementation(m2);
        method_setImplementation(m2, (IMP)HConnErr);
        ConnLog(@"hook -[GCDAsyncSocket connectToHost:onPort:error:]");
    }
    return YES;
}

// ---- 2. 连接事件回调（成功 / 被踢 / 断开原因）----
//
//  只处理「返回值 void 且参数全是对象」或零参的回调，其它一律跳过，
//  避免 ABI 不符（如带 uint16_t port 的 didConnectToHost:port:）。

static NSMutableSet *gDoneMethods;

static void HookVoidLog(Class c, SEL sel, NSString *tag) {
    Method m = class_getInstanceMethod(c, sel);
    if (!m) return;
    if (!gDoneMethods) gDoneMethods = [NSMutableSet set];
    NSValue *key = [NSValue valueWithPointer:(const void *)m];
    if ([gDoneMethods containsObject:key]) return;      // 继承来的同一 Method 只包一次
    NSMethodSignature *sig = [c instanceMethodSignatureForSelector:sel];
    if (!sig) return;
    const char *rt = sig.methodReturnType;
    if (!rt || rt[0] != 'v') return;
    NSUInteger n = sig.numberOfArguments;
    if (n < 2 || n > 4) return;
    for (NSUInteger i = 2; i < n; i++)
        if ([sig getArgumentTypeAtIndex:i][0] != '@') return;

    IMP orig = method_getImplementation(m);
    SEL s = sel;
    IMP repl = nil;
    if (n == 2) {
        repl = imp_implementationWithBlock(^(id obj) {
            ConnLog([NSString stringWithFormat:@"事件 %@", NSStringFromSelector(s)]);
            ((void (*)(id, SEL))orig)(obj, s);
        });
    } else if (n == 3) {
        repl = imp_implementationWithBlock(^(id obj, id a) {
            NSString *d = [a isKindOfClass:[NSError class]]
                ? [(NSError *)a localizedDescription] : [a description];
            ConnLog([NSString stringWithFormat:@"事件 %@ %@", NSStringFromSelector(s), d ?: @"(nil)"]);
            ((void (*)(id, SEL, id))orig)(obj, s, a);
        });
    } else {
        repl = imp_implementationWithBlock(^(id obj, id a, id b) {
            ConnLog([NSString stringWithFormat:@"事件 %@ %@ %@", NSStringFromSelector(s), a, b]);
            ((void (*)(id, SEL, id, id))orig)(obj, s, a, b);
        });
    }
    if (!repl) return;
    method_setImplementation(m, repl);
    [gDoneMethods addObject:key];
}

static void InstallConnDelegateHooks(void) {
    NSArray<NSString *> *sels = @[
        @"connectionCoreDidConnect",
        @"connectionCoreWillConnect",
        @"connectionCoreDidDisconnect:",
        @"connectionCoreDidReceiveSessionTimeout",
        @"connectionDidDisconnectWithError:",
        @"socketDidDisconnect:withError:"
    ];
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)(n + 1));
    if (!list) return;
    n = objc_getClassList(list, n);
    NSUInteger hit = 0;
    for (int i = 0; i < n; i++) {
        Class c = list[i];
        for (NSString *sn in sels) {
            if (class_getInstanceMethod(c, NSSelectorFromString(sn))) {
                HookVoidLog(c, NSSelectorFromString(sn), @"事件");
                hit++;
            }
        }
    }
    free(list);
    ConnLog([NSString stringWithFormat:@"连接事件 hook 命中 %lu 处", (unsigned long)hit]);
}

// ---- 3. 原始 TCP 端口可达性（不经过任何 hook，独立 socket 实测）----

static NSMutableDictionary<NSString *, NSString *> *gTcp;
static NSUInteger gTcpStarted;

static NSString *TCPProbeOnce(NSString *host, int port, int sec) {
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    char ps[8];
    snprintf(ps, sizeof ps, "%d", port);
    if (getaddrinfo(host.UTF8String, ps, &hints, &res) != 0 || !res) return @"DNS 失败";

    NSString *result = @"超时";
    for (struct addrinfo *p = res; p; p = p->ai_next) {
        int fd = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (fd < 0) continue;
        int fl = fcntl(fd, F_GETFL, 0);
        fcntl(fd, F_SETFL, fl | O_NONBLOCK);
        int r = connect(fd, p->ai_addr, (socklen_t)p->ai_addrlen);
        if (r == 0) { result = @"已连接"; close(fd); break; }
        if (errno == EINPROGRESS) {
            fd_set w;
            FD_ZERO(&w);
            FD_SET(fd, &w);
            struct timeval tv;
            tv.tv_sec = sec;
            tv.tv_usec = 0;
            int rv = select(fd + 1, NULL, &w, NULL, &tv);
            if (rv > 0) {
                int soerr = 0;
                socklen_t len = sizeof soerr;
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &len);
                if (soerr == 0) { result = @"已连接"; close(fd); break; }
                result = [NSString stringWithFormat:@"拒绝(%d)", soerr];
            } else {
                result = rv == 0 ? @"超时" : [NSString stringWithFormat:@"select错误(%d)", errno];
            }
        } else {
            result = [NSString stringWithFormat:@"错误(%d)", errno];
        }
        close(fd);
    }
    freeaddrinfo(res);
    return result;
}

static void StartTCPProbes(void) {
    if (gTcpStarted++) return;
    NSArray<NSArray *> *targets = @[
        @[@"api.52tt.com",    @8888],
        @[@"api.52tt.com",    @443],
        @[@"node.52tt.com",   @8888],
        @[@"node.52tt.com",   @9566],
        @[@"apiv2.52tt.com",  @443],
        @[@"ios.ttyuyin.com", @8888]
    ];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        for (NSArray *t in targets) {
            NSString *host = t[0];
            int port = [t[1] intValue];
            NSString *r = TCPProbeOnce(host, port, 4);
            NSString *k = [NSString stringWithFormat:@"%@:%d", host, port];
            LockInit();
            [gLock lock];
            if (!gTcp) gTcp = [NSMutableDictionary dictionary];
            gTcp[k] = r;
            [gLock unlock];
        }
    });
}

// ---- 4. 服务端地址 / 代理配置写入日志 ----
//
//  TT 内置了一份兜底地址（addrs = ["lvs.52tt.com","121.36.98.27"]）。
//  真正可用的地址由服务端下发后覆盖它。把每一次写入都记下来，
//  就能判断「下发到底有没有成功」——这是这次最关键的一环。

static void HookOneObjArg(Class c, SEL sel, BOOL isClassMethod, int kind);
static void HookOwnMethods(Class c, NSArray<NSString *> *names, int kind);

// kind: 1 地址配置 / 2 弹窗文案
static void HookOneObjArg(Class c, SEL sel, BOOL isClassMethod, int kind) {
    Class holder = isClassMethod ? object_getClass(c) : c;
    if (!holder) return;
    Method m = class_getInstanceMethod(holder, sel);
    if (!m) return;
    if (!gDoneMethods) gDoneMethods = [NSMutableSet set];
    NSValue *key = [NSValue valueWithPointer:(const void *)m];
    if ([gDoneMethods containsObject:key]) return;
    NSMethodSignature *sig = isClassMethod ? [c methodSignatureForSelector:sel]
                                          : [c instanceMethodSignatureForSelector:sel];
    if (!sig) return;
    const char *rt = sig.methodReturnType;
    if (!rt || rt[0] != 'v') return;
    if (sig.numberOfArguments != 3) return;
    if ([sig getArgumentTypeAtIndex:2][0] != '@') return;

    IMP orig = method_getImplementation(m);
    SEL sel2 = sel;
    Class cls = c;
    BOOL isCls = isClassMethod;
    IMP repl = imp_implementationWithBlock(^(id obj, id val) {
        NSString *v = [val isKindOfClass:[NSString class]] ? (NSString *)val : [val description];
        if (v.length > 500) v = [[v substringToIndex:500] stringByAppendingString:@"…"];
        NSString *who = [NSString stringWithFormat:@"%c[%@ %@]",
                         isCls ? '+' : '-', NSStringFromClass(cls), NSStringFromSelector(sel2)];
        if (kind == 2) {
            NSArray *st = [NSThread callStackSymbols];
            NSUInteger n = MIN((NSUInteger)9, st.count);
            NSString *frames = [[st subarrayWithRange:NSMakeRange(0, n)]
                                componentsJoinedByString:@"\n      "];
            AddAlert([NSString stringWithFormat:@"%@ = %@\n      栈:\n      %@", who, v, frames]);
        } else {
            AddAddr([NSString stringWithFormat:@"%@ = %@", who, v]);
        }
        ((void (*)(id, SEL, id))orig)(obj, sel2, val);
    });
    method_setImplementation(m, repl);
    [gDoneMethods addObject:key];
}

static void ScanSetters(void) {
    NSArray<NSString *> *names = @[
        @"setAddrList:", @"setAddrs:", @"setAddr:", @"setAddresses:", @"setIpList:",
        @"setProxyList:", @"setProxyId:", @"setHasSubEnv:", @"setSharedAccountProxy:",
        @"setProxyHost:", @"setProxyPort:", @"setProxyURL:", @"setClusterName:",
        @"setGwid:", @"setNodeId:", @"setMasterAddr:", @"setBackupAddr:"
    ];
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)(n + 1));
    if (!list) return;
    n = objc_getClassList(list, n);
    for (int i = 0; i < n; i++) HookOwnMethods(list[i], names, 1);
    free(list);
    Ev(@"地址", @"地址/代理配置 setter 扫描完成（%d 个类）", n);
}

// ---- 5. DNS 解析实测 ----

static NSString *ResolveAll(NSString *host) {
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    int rc = getaddrinfo(host.UTF8String, NULL, &hints, &res);
    double cost = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
    if (rc != 0 || !res) {
        NSString *e = [NSString stringWithUTF8String:gai_strerror(rc)];
        return [NSString stringWithFormat:@"解析失败(%d %@) %.0fms", rc, e ?: @"?", cost];
    }
    NSMutableArray *ips = [NSMutableArray array];
    for (struct addrinfo *p = res; p; p = p->ai_next) {
        char buf[80] = {0};
        if (p->ai_family == AF_INET) {
            inet_ntop(AF_INET, &((struct sockaddr_in *)p->ai_addr)->sin_addr, buf, sizeof buf);
        } else if (p->ai_family == AF_INET6) {
            inet_ntop(AF_INET6, &((struct sockaddr_in6 *)p->ai_addr)->sin6_addr, buf, sizeof buf);
        } else continue;
        NSString *x = [NSString stringWithUTF8String:buf];
        if (x && ![ips containsObject:x]) [ips addObject:x];
    }
    freeaddrinfo(res);
    NSString *r = ips.count ? [ips componentsJoinedByString:@","] : @"无记录";
    return [NSString stringWithFormat:@"%@  (%.0fms)", r, cost];
}

static void RunDNSCheck(void) {
    NSMutableArray *hosts = [NSMutableArray arrayWithArray:@[
        @"lvs.52tt.com", @"node.52tt.com", @"api.52tt.com",
        @"apiv2.52tt.com", @"anno.52tt.com", @"ios.ttyuyin.com"
    ]];
    LockInit();
    [gLock lock];
    for (NSString *h in gDialHosts) if (![hosts containsObject:h]) [hosts addObject:h];
    [gLock unlock];

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        for (NSString *h in hosts) {
            BOOL isIP = (h.length && [[h componentsSeparatedByString:@"."] count] == 4 &&
                         [h rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet]
                            invertedSet]].location == NSNotFound);
            NSString *r = isIP ? @"已是 IP，无需解析" : ResolveAll(h);
            LockInit();
            [gLock lock];
            if (!gDNS) gDNS = [NSMutableDictionary dictionary];
            gDNS[h] = r;
            [gLock unlock];
            Ev(@"DNS", @"%@ → %@", h, r);
        }
    });
}

// ---- 6. 连接成功回调 + 拨号目标采集 ----

static void HookDidConnect(void) {
    NSArray<NSString *> *sels = @[@"socket:didConnectToHost:port:"];
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)(n + 1));
    if (!list) return;
    n = objc_getClassList(list, n);
    NSUInteger hit = 0;
    for (int i = 0; i < n; i++) {
        Class c = list[i];
        for (NSString *sn in sels) {
            SEL s = NSSelectorFromString(sn);
            Method m = class_getInstanceMethod(c, s);
            if (!m) continue;
            if (!gDoneMethods) gDoneMethods = [NSMutableSet set];
            NSValue *key = [NSValue valueWithPointer:(const void *)m];
            if ([gDoneMethods containsObject:key]) continue;
            NSMethodSignature *sig = [c instanceMethodSignatureForSelector:s];
            if (!sig || sig.numberOfArguments != 4) continue;
            if ([sig getArgumentTypeAtIndex:2][0] != '@') continue;
            IMP orig = method_getImplementation(m);
            SEL ss = s;
            IMP repl = imp_implementationWithBlock(^(id obj, id sock, NSString *host, uint16_t port) {
                ConnLog([NSString stringWithFormat:@"已连上 %@:%u", host, (unsigned)port]);
                ((void (*)(id, SEL, id, NSString *, uint16_t))orig)(obj, ss, sock, host, port);
            });
            method_setImplementation(m, repl);
            [gDoneMethods addObject:key];
            hit++;
        }
    }
    free(list);
    Ev(@"连接", @"didConnect 回调 hook %lu 处", (unsigned long)hit);
}

// ---- 7. HTTP 请求挂起检测（解释「只有 → 没有 ←」）----

static void (*oResume)(id, SEL);
static const void *kResumeStart = &kResumeStart;

static void HResume(id self, SEL _cmd) {
    if (!objc_getAssociatedObject(self, kResumeStart)) {
        objc_setAssociatedObject(self, kResumeStart,
                                 @(CFAbsoluteTimeGetCurrent()), OBJC_ASSOCIATION_RETAIN);
        NSString *u = nil, *m = nil;
        @try {
            NSURLRequest *rq = [self valueForKey:@"originalRequest"];
            u = rq.URL.absoluteString;
            m = rq.HTTPMethod;
        } @catch (__unused NSException *e) {}
        if (u.length) {
            Ev(@"HTTP", @"发起 %@ %@", m ?: @"?", u);
            __weak id weakTask = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)),
                           dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
                id t = weakTask;
                if (!t) return;
                long st = -1;
                @try { st = [[t valueForKey:@"state"] longValue]; } @catch (__unused NSException *e) {}
                if (st == 0) AddHang([NSString stringWithFormat:@"挂住 >8s  %@ %@", m ?: @"?", u]);
            });
        }
    }
    if (oResume) oResume(self, _cmd);
}

static void InstallHTTPHangHook(void) {
    Class c = NSClassFromString(@"NSURLSessionTask");
    if (!c) return;
    Method m = class_getInstanceMethod(c, @selector(resume));
    if (!m || oResume) return;
    oResume = (void (*)(id, SEL))method_getImplementation(m);
    method_setImplementation(m, (IMP)HResume);
    Ev(@"HTTP", @"已挂 NSURLSessionTask.resume（8s 挂起检测）");
}

// ---- 8. 错误弹窗 / toast 捕获（带调用栈）----

// 只 hook「在这个类自己身上定义」的方法，避免把父类的方法（如 UIViewController.setTitle:）一起端了
static void HookOwnMethods(Class c, NSArray<NSString *> *names, int kind) {
    unsigned int cnt = 0;
    Method *ms = class_copyMethodList(c, &cnt);
    if (ms) {
        for (unsigned int i = 0; i < cnt; i++) {
            NSString *sn = NSStringFromSelector(method_getName(ms[i]));
            if ([names containsObject:sn]) HookOneObjArg(c, method_getName(ms[i]), NO, kind);
        }
        free(ms);
    }
    Class meta = object_getClass(c);
    ms = class_copyMethodList(meta, &cnt);
    if (ms) {
        for (unsigned int i = 0; i < cnt; i++) {
            NSString *sn = NSStringFromSelector(method_getName(ms[i]));
            if ([names containsObject:sn]) HookOneObjArg(c, method_getName(ms[i]), YES, kind);
        }
        free(ms);
    }
}

static void HookAlertMessages(void) {
    // 系统弹窗：只抓 UIAlertController 自己的 setMessage:
    Class ac = NSClassFromString(@"UIAlertController");
    if (ac) HookOwnMethods(ac, @[@"setMessage:"], 2);

    NSArray<NSString *> *sels = @[
        @"showToast:", @"makeToast:", @"showTip:", @"showMsg:", @"showInfo:",
        @"showError:", @"showMessage:", @"showText:", @"showWithStatus:",
        @"toast:", @"showToastMessage:", @"showErrorMessage:", @"showNotice:", @"showHint:"
    ];
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)(n + 1));
    if (!list) return;
    n = objc_getClassList(list, n);
    NSUInteger hit = 0;
    for (int i = 0; i < n; i++) {
        Class c = list[i];
        for (NSString *sn in sels) {
            SEL s = NSSelectorFromString(sn);
            if (class_getInstanceMethod(c, s)) { HookOneObjArg(c, s, NO, 2); hit++; }
            if (class_getInstanceMethod(object_getClass(c), s)) { HookOneObjArg(c, s, YES, 2); hit++; }
        }
    }
    free(list);
    Ev(@"弹窗", @"弹窗/toast 方法 hook 命中 %lu 处", (unsigned long)hit);
}

#pragma mark - 谁弹的 -100005：本地化 key + 调用栈
//
//  -100005 的文案来自 Localizable.strings 的 err_def_network。
//  不管它最后画成 HUD 还是 alert，取值那一刻一定会过 -[NSBundle localizedStringForKey:value:table:]，
//  在这里拦截并抓栈，就能知道到底是哪个模块报的错。

typedef NSString *(*FnLocStr)(id, SEL, NSString *, NSString *, NSString *);
static FnLocStr oLocStr;

static NSString *HLocStr(id self, SEL _cmd, NSString *key, NSString *value, NSString *table) {
    NSString *r = oLocStr ? oLocStr(self, _cmd, key, value, table) : value;
    if (key.length && [key rangeOfString:@"err" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        NSArray *st = [NSThread callStackSymbols];
        NSUInteger n = MIN((NSUInteger)12, st.count);
        NSString *frames = [[st subarrayWithRange:NSMakeRange(0, n)]
                            componentsJoinedByString:@"\n      "];
        AddErrKey([NSString stringWithFormat:@"key=%@  →  “%@”\n      栈:\n      %@",
                   key, r ?: @"", frames]);
    }
    return r;
}

static void HookLocalizedErrorKeys(void) {
    if (oLocStr) return;
    Method m = class_getInstanceMethod([NSBundle class], @selector(localizedStringForKey:value:table:));
    if (!m) { Ev(@"错误文案", @"未找到 -[NSBundle localizedStringForKey:value:table:]"); return; }
    oLocStr = (FnLocStr)method_getImplementation(m);
    method_setImplementation(m, (IMP)HLocStr);
    Ev(@"错误文案", @"已接管 localizedStringForKey:value:table:（只记 key 含 err 的）");
}

#pragma mark - 52tt 接口响应正文（补上 delegate 型请求「只有 → 没有 ←」的空白）

static BOOL IsTTHost(NSURL *u) {
    NSString *h = u.host.lowercaseString;
    if (!h.length) return NO;
    return [h hasSuffix:@"52tt.com"] || [h hasSuffix:@"ttyuyin.com"];
}

static NSString *PreviewData(NSData *d) {
    if (!d.length) return @"0B";
    NSString *t = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (!t.length) {
        NSUInteger n = MIN(d.length, (NSUInteger)24);
        NSMutableString *hx = [NSMutableString string];
        const unsigned char *b = d.bytes;
        for (NSUInteger i = 0; i < n; i++) [hx appendFormat:@"%02x", b[i]];
        return [NSString stringWithFormat:@"<%luB 非明文> %@", (unsigned long)d.length, hx];
    }
    if (t.length > 600) t = [[t substringToIndex:600] stringByAppendingString:@"…"];
    return [NSString stringWithFormat:@"<%luB> %@", (unsigned long)d.length, t];
}

static NSMutableSet *gRespDone;

static void HookRespClasses(void) {
    NSArray<NSString *> *sels = @[@"URLSession:dataTask:didReceiveData:",
                                  @"URLSession:task:didCompleteWithError:"];
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)(n + 1));
    if (!list) return;
    n = objc_getClassList(list, n);
    if (!gRespDone) gRespDone = [NSMutableSet set];
    NSUInteger hit = 0;

    for (int i = 0; i < n; i++) {
        Class c = list[i];
        if (class_isMetaClass(c)) continue;
        for (NSUInteger k = 0; k < sels.count; k++) {
            SEL sel = NSSelectorFromString(sels[k]);
            Method m = class_getInstanceMethod(c, sel);
            if (!m) continue;
            NSMethodSignature *sig = [c instanceMethodSignatureForSelector:sel];
            if (!sig || sig.numberOfArguments != 4) continue;
            if (strcmp(sig.methodReturnType, "v") != 0) continue;
            BOOL ok = YES;
            for (NSUInteger a = 2; a < 4; a++)
                if ([sig getArgumentTypeAtIndex:a][0] != '@') { ok = NO; break; }
            if (!ok) continue;
            NSValue *key = [NSValue valueWithPointer:(const void *)m];
            if ([gRespDone containsObject:key]) continue;   // 继承来的同一 Method 只包一次
            [gRespDone addObject:key];

            IMP orig = method_getImplementation(m);
            SEL cs = sel;
            if (k == 0) {
                method_setImplementation(m, imp_implementationWithBlock(
                    ^(id obj, NSURLSession *ses, NSURLSessionDataTask *task, NSData *d) {
                        @autoreleasepool {
                            NSURL *u = task.originalRequest.URL;
                            if (IsTTHost(u)) {
                                NSHTTPURLResponse *r = (NSHTTPURLResponse *)task.response;
                                AddResp([NSString stringWithFormat:@"← %@ %ld  %@",
                                         u.path ?: u.absoluteString,
                                         (long)r.statusCode, PreviewData(d)]);
                            }
                        }
                        ((void (*)(id, SEL, id, id, id))orig)(obj, cs, ses, task, d);
                    }));
            } else {
                method_setImplementation(m, imp_implementationWithBlock(
                    ^(id obj, NSURLSession *ses, NSURLSessionTask *task, NSError *e) {
                        @autoreleasepool {
                            NSURL *u = task.originalRequest.URL;
                            if (IsTTHost(u)) {
                                NSHTTPURLResponse *r = (NSHTTPURLResponse *)task.response;
                                AddResp([NSString stringWithFormat:@"完成 %@  %ld  收 %luB  发 %luB  错误=%@",
                                         u.path ?: u.absoluteString,
                                         (long)r.statusCode,
                                         (unsigned long)task.countOfBytesReceived,
                                         (unsigned long)task.countOfBytesSent,
                                         e.localizedDescription ?: @"无"]);
                            }
                        }
                        ((void (*)(id, SEL, id, id, id))orig)(obj, cs, ses, task, e);
                    }));
            }
            hit++;
        }
    }
    free(list);
    Ev(@"接口", @"52tt 接口响应 hook 命中 %lu 个方法（%lu 个类已扫描）", (unsigned long)hit, (unsigned long)n);
}

#pragma mark - 报告

static NSString *KCReport(void) {
    NSMutableString *s = [NSMutableString string];
    NSArray *ask, *note, *conn, *timeline, *addrCfg, *hang, *alert, *errKey, *resp;
    NSDictionary *pb, *tcp, *dns;
    LockInit();
    [gLock lock];
    ask = [gGroupAsk copy] ?: @[];
    note = [gNote copy] ?: @[];
    conn = [gConn copy] ?: @[];
    timeline = [gTimeline copy] ?: @[];
    addrCfg = [gAddrCfg copy] ?: @[];
    hang = [gHang copy] ?: @[];
    alert = [gAlert copy] ?: @[];
    errKey = [gErrKey copy] ?: @[];
    resp = [gResp copy] ?: @[];
    dns = [gDNS copy] ?: @{};
    pb = [gProbe copy] ?: @{};
    tcp = [gTcp copy] ?: @{};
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
    [s appendFormat:@"  已改写的方法数 : %lu（凡是最后一个参数是 accessGroup 的，都换成 nil）\n",
        (unsigned long)gHookedClasses];
    for (NSString *x in note) [s appendFormat:@"  %@\n", x];

    [s appendString:@"\n【连通性】\n"];
    if (!pb.count) [s appendString:@"  探测中…\n"];
    else for (NSString *k in pb) [s appendFormat:@"  %@ = %@\n", k, pb[k]];

    [s appendString:@"\n【长连接探针 · 登录的真正通道】\n"];
    [s appendFormat:@"  本次已强制快速失败的下线地址次数 : %ld（上限 80）\n", (long)gFastFailCount];
    if (!conn.count) [s appendString:@"  (暂无。登录走自建 TCP 长连接，点一次登录再刷新)\n"];
    for (NSString *x in conn) [s appendFormat:@"  %@\n", x];

    [s appendString:@"\n【原始 TCP 端口实测】\n"];
    if (!tcp.count) [s appendString:@"  探测中…\n"];
    else {
        NSArray *keys = [[tcp allKeys] sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *k in keys) [s appendFormat:@"  %@ = %@\n", k, tcp[k]];
    }

    [s appendString:@"\n【服务端下发地址 / 代理配置 · 每次写入】\n"];
    if (!addrCfg.count) [s appendString:@"  (暂无写入。若一直是空 → 下发根本没到，App 只能用内置兜底地址)\n"];
    for (NSString *x in addrCfg) [s appendFormat:@"  %@\n", x];

    [s appendString:@"\n【DNS 解析实测】\n"];
    if (!dns.count) [s appendString:@"  解析中…\n"];
    else {
        NSArray *keys = [[dns allKeys] sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *k in keys) [s appendFormat:@"  %-16@ → %@\n", k, dns[k]];
    }

    [s appendString:@"\n【HTTP 挂住 · 有 → 没有 ←】\n"];
    if (!hang.count) [s appendString:@"  (无)\n"];
    for (NSString *x in hang) [s appendFormat:@"  %@\n", x];

    [s appendString:@"\n【52tt 接口响应 · 补上 delegate 型请求的响应】\n"];
    if (!resp.count) [s appendString:@"  (暂无 52tt 域名的响应)\n"];
    for (NSString *x in resp) [s appendFormat:@"  %@\n", x];

    [s appendString:@"\n【-100005 是谁弹的 · 本地化 key + 调用栈】\n"];
    if (!errKey.count) [s appendString:@"  (暂无。点一次登录失败再刷新)\n"];
    for (NSString *x in errKey) [s appendFormat:@"  %@\n", x];

    [s appendString:@"\n【错误弹窗 / 文案 + 调用栈】\n"];
    if (!alert.count) [s appendString:@"  (暂无。点登录失败后回来刷新)\n"];
    for (NSString *x in alert) [s appendFormat:@"  %@\n", x];

    [s appendString:@"\n【时间线 · 最近 60 条】\n"];
    if (!timeline.count) [s appendString:@"  (暂无)\n"];
    else {
        NSUInteger from = timeline.count > 60 ? timeline.count - 60 : 0;
        for (NSUInteger i = from; i < timeline.count; i++)
            [s appendFormat:@"  %@\n", timeline[i]];
    }

    [s appendString:@"\n【怎么看】\n"];
    [s appendString:@"  · 默认组 add=OK，KS98J4RYQ2 组 add=-34018 → 证书无原厂钥匙串组，已自动降级\n"];
    [s appendString:@"  · TT 请求组里出现 group.guildrealtimevoice.tt.com → App Group 也在用钥匙串\n"];
    [s appendString:@"  · 长连接有「拨号」但随后「事件 didDisconnect」→ 握手/服务端校验拒绝\n"];
    [s appendString:@"  · 长连接有「拨号」且无断开、也没有后续登录 → 登录包发出去了没回应\n"];
    [s appendString:@"  · 完全没有「拨号」→ 连服务器地址列表都没拿到，卡在配置接口\n"];
    [s appendString:@"  · 端口实测「超时/拒绝」而 443 通 → 网关端口被网络阻断，需代理或换网\n"];
    [s appendString:@"  · 地址配置一直为空 + 拨号对象是 lvs.52tt.com / 121.36.98.27 → 下发失败，用的是内置僵尸地址\n"];
    [s appendString:@"  · DNS 里某域名「解析失败」→ 该域名在当前网络根本不存在，拨它必然超时\n"];
    [s appendString:@"  · 【-100005 是谁弹的】里出现 Login/Passport/Auth 栈帧 → 就是登录模块本地判网络失败\n"];
    [s appendString:@"  · 【52tt 接口响应】里看到地址/网关字段 → 那就是下发通道，改它就能救\n"];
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
        gT0 = CFAbsoluteTimeGetCurrent();
        Ev(@"启动", @"模块加载 bundle=%@ v%@", [[NSBundle mainBundle] bundleIdentifier],
           [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);
        // 启动路径只做最小动作：不 dlopen、不读文件、不发请求。
        // dlopen Security 推迟到打开面板做自检时（SelfTest 内部会调 ResolveSecItem）。
        @try {
            HookLocalizedErrorKeys();   // 最先装：登录可能 1 秒内就失败
            InstallGroupNeutralizer();
            Ev(@"启动", @"钥匙串 accessGroup 改写完成，共 %lu 个方法",
               (unsigned long)gHookedClasses);
            RetryPanelHook(20);

            InstallHTTPHangHook();

            // 长连接探针：GCDAsyncSocket 可能比本模块晚加载，分三次尝试，静默重试
            for (NSNumber *delay in @[@0.8, @2.0, @4.5]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                   (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                               dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
                    @autoreleasepool {
                        if (!oConnTO)   InstallSocketHooks();
                        if (!gDoneMethods) { InstallConnDelegateHooks(); HookDidConnect(); }
                        static BOOL scanned = NO;
                        if (!scanned) {
                            scanned = YES;
                            ScanSetters();
                            HookAlertMessages();
                            HookRespClasses();
                        }
                    }
                });
            }

            for (NSNumber *delay in @[@5.0, @9.0, @14.0, @20.0]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                   (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (delay.doubleValue < 5.5) { StartProbes(); StartTCPProbes(); }
                    RunDNSCheck();
                });
            }
        } @catch (NSException *e) {
            KCLog([NSString stringWithFormat:@"初始化异常 %@", e.reason]);
            Ev(@"启动", @"初始化异常 %@", e.reason);
        }
        NSLog(@"[TTVKC] 模块已装（v9 快速失败 + 错误来源 + 接口响应）");
        Ev(@"启动", @"模块已装 v9");
    }
}
