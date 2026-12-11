//
//  TTVoiceTweak.m — TT语音 环境诊断版（纯 Objective-C）
//  目标：com.yiyou.tt 6.65.3
//
//  本版不做任何业务功能，只做两件事：
//    1) 读出当前实际生效的签名环境：Bundle ID、App Group 是否可用、有无描述文件/收据
//    2) 对 TT 的关键域名做真实网络探测，打印 HTTP 状态码或系统错误码
//
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <string.h>

static NSMutableArray<NSString *> *gLog;
static UITextView *gTextView;

static void TTVAppend(NSString *line) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gTextView) {
            gTextView.text = [gTextView.text stringByAppendingFormat:@"%@\n", line];
            NSRange r = NSMakeRange(gTextView.text.length, 0);
            [gTextView scrollRangeToVisible:r];
        }
    });
}

#pragma mark - 环境采集

static NSString *TTVAuditEnvironment(void) {
    NSMutableString *s = [NSMutableString string];
    NSBundle *main = [NSBundle mainBundle];
    [s appendFormat:@"【身份】\n"];
    [s appendFormat:@"  Bundle ID      : %@\n", [main bundleIdentifier]];
    [s appendFormat:@"  短版本         : %@\n", [main objectForInfoDictionaryKey:@"CFBundleShortVersionString"]];
    [s appendFormat:@"  Build          : %@\n", [main objectForInfoDictionaryKey:@"CFBundleVersion"]];
    NSString *provPath = [main pathForResource:@"embedded" ofType:@"mobileprovision"];
    [s appendFormat:@"  描述文件       : %@\n", provPath ? @"存在" : @"不存在（重签包正常）"];
    NSURL *receipt = [main appStoreReceiptURL];
    BOOL hasReceipt = receipt && [[NSFileManager defaultManager] fileExistsAtPath:receipt.path];
    [s appendFormat:@"  App Store 收据 : %@\n", hasReceipt ? @"存在" : @"不存在（重签包正常）"];
    [s appendFormat:@"  沙盒           : %@\n", NSHomeDirectory()];

    [s appendString:@"\n【App Group】\n"];
    NSString *groupID = @"group.guildrealtimevoice.tt.com";
    NSURL *gu = [[NSFileManager defaultManager] containerURLForSecurityApplicationGroupIdentifier:groupID];
    [s appendFormat:@"  %@\n", groupID];
    if (gu) {
        [s appendFormat:@"    容器 URL     : %@\n", gu.path];
        BOOL canWrite = [[NSFileManager defaultManager] isWritableFileContentsAtPath:gu.path];
        [s appendFormat:@"    可写         : %@\n", canWrite ? @"是" : @"否"];
    } else {
        [s appendString:@"    容器 URL     : nil  ← 证书没有这个 App Group 授权\n"];
    }
    NSUserDefaults *g = [[NSUserDefaults alloc] initWithSuiteName:groupID];
    if (g) {
        NSDictionary *gd = [g dictionaryRepresentation];
        [s appendFormat:@"    UserDefaults : %@（键数 %lu）\n", gd ? @"可读" : @"nil", (unsigned long)gd.count];
        NSArray *keys = [[gd allKeys] sortedArrayUsingSelector:@selector(compare:)];
        NSUInteger n = MIN(keys.count, 12);
        for (NSUInteger i = 0; i < n; i++) {
            NSString *k = keys[i];
            NSString *vs = [gd[k] description];
            if (vs.length > 60) vs = [[vs substringToIndex:60] stringByAppendingString:@"..."];
            [s appendFormat:@"      . %@ = %@\n", k, vs];
        }
    } else {
        [s appendString:@"    UserDefaults : nil\n"];
    }
    return s;
}
#pragma mark - 网络探测

static NSString *TTVDoProbe(NSString *urlString) {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return [NSString stringWithFormat:@"%@ -> URL 非法", urlString];
    __block NSString *result = @"超时（13秒内无回调）";
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 10.0;
    req.HTTPMethod = @"GET";
    [req setValue:@"TTVoice-Diagnostic/1.0" forHTTPHeaderField:@"User-Agent"];
    NSURLSessionDataTask *task =
        [[NSURLSession sharedSession] dataTaskWithRequest:req
                                        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err) {
            result = [NSString stringWithFormat:@"%@\n    失败 [%@ %ld] %@",
                      urlString, err.domain, (long)err.code, err.localizedDescription];
        } else if ([resp isKindOfClass:[NSHTTPURLResponse class]]) {
            NSHTTPURLResponse *h = (NSHTTPURLResponse *)resp;
            result = [NSString stringWithFormat:@"%@\n    HTTP %ld，收到 %lu 字节",
                      urlString, (long)h.statusCode, (unsigned long)data.length];
        } else {
            result = [NSString stringWithFormat:@"%@\n    有响应但非 HTTP（%@）", urlString, [resp class]];
        }
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(13.0 * NSEC_PER_SEC)));
    return result;
}

static NSArray<NSString *> *TTVProbeTargets(void) {
    return @[
        @"https://node.52tt.com/",
        @"https://api.52tt.com/",
        @"https://apiv2.52tt.com/",
        @"https://app.52tt.com/",
        @"https://www.52tt.com/",
    ];
}

#pragma mark - 诊断页

@interface TTVDiagVC : UIViewController
@property (nonatomic, strong) UITextView *tv;
@end

@implementation TTVDiagVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    CGFloat w = self.view.bounds.size.width;
    CGFloat h = self.view.bounds.size.height;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 52, w - 32, 28)];
    title.text = @"TT Voice 环境诊断";
    title.font = [UIFont boldSystemFontOfSize:19];
    [self.view addSubview:title];

    self.tv = [[UITextView alloc] initWithFrame:CGRectMake(12, 88, w - 24, h - 200)];
    self.tv.editable = NO;
    self.tv.font = [UIFont fontWithName:@"Menlo" size:11] ?: [UIFont systemFontOfSize:11];
    self.tv.backgroundColor = [UIColor secondarySystemBackgroundColor];
    self.tv.layer.cornerRadius = 8;
    self.tv.textContainerInset = UIEdgeInsetsMake(8, 8, 8, 8);
    self.tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.tv];
    gTextView = self.tv;

    UIButton *recheck = [UIButton buttonWithType:UIButtonTypeSystem];
    recheck.frame = CGRectMake(12, h - 96, (w - 36) / 2, 44);
    [recheck setTitle:@"重新检测" forState:UIControlStateNormal];
    recheck.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    recheck.backgroundColor = [UIColor systemBlueColor];
    [recheck setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    recheck.layer.cornerRadius = 10;
    [recheck addTarget:self action:@selector(runAll) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:recheck];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(24 + (w - 36) / 2, h - 96, (w - 36) / 2, 44);
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:16];
    close.backgroundColor = [UIColor tertiarySystemBackgroundColor];
    [close setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
    close.layer.cornerRadius = 10;
    [close addTarget:self action:@selector(dismissSelf) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:close];

    [self runAll];
}

- (void)dismissSelf {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)runAll {
    self.tv.text = @"";
    gTextView = self.tv;
    TTVAppend(TTVAuditEnvironment());
    TTVAppend(@"【网络探测 · 结果逐条追加】");
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        for (NSString *u in TTVProbeTargets()) {
            TTVAppend(TTVDoProbe(u));
        }
        TTVAppend(@"\n【怎么看】");
        TTVAppend(@"  HTTP 2xx/3xx/4xx -> 网络层正常，问题在上层");
        TTVAppend(@"  -1200/-9802 -> TLS 握手失败");
        TTVAppend(@"  -1009/-1001 -> 真断网或超时");
        TTVAppend(@"  App Group 为 nil -> 登录态存不下来");
    });
}

@end

#pragma mark - 长按触发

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
}

- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    UIViewController *vc = [UIApplication sharedApplication].keyWindow.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if (!vc) return;
    TTVDiagVC *d = [TTVDiagVC new];
    d.modalPresentationStyle = UIModalPresentationFullScreen;
    [vc presentViewController:d animated:YES completion:nil];
}

@end

#pragma mark - 入口

__attribute__((constructor)) static void TTVInit(void) {
    @autoreleasepool {
        gLog = [NSMutableArray array];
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
