#import "KLNetworkDiagnosticsViewController.h"
#import "KLTheme.h"
#import "KLComponents.h"
#import "KLHttp.h"
#import "KLBangumiAPI.h"
#import "KLStore.h"

#import <netdb.h>
#import <sys/socket.h>
#import <arpa/inet.h>
#import <string.h>

@interface KLNetworkDiagnosticsViewController ()
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, strong) NSMutableString *log;
@property (nonatomic, strong) NSArray *tests;
@property (nonatomic, assign) NSInteger testIndex;
@property (nonatomic, assign) BOOL running;
@end

@implementation KLNetworkDiagnosticsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"网络诊断";
    self.view.backgroundColor = [KLTheme background];
    if ([self respondsToSelector:@selector(setAutomaticallyAdjustsScrollViewInsets:)]) {
        self.automaticallyAdjustsScrollViewInsets = YES;
    }

    self.textView = [[UITextView alloc] initWithFrame:self.view.bounds];
    self.textView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.textView.backgroundColor = [KLTheme background];
    self.textView.textColor = [KLTheme textPrimary];
    self.textView.font = [UIFont fontWithName:@"Menlo" size:10] ?: [KLTheme font:10];
    self.textView.editable = NO;
    self.textView.alwaysBounceVertical = YES;
    self.textView.textContainerInset = UIEdgeInsetsMake(12, 12, 24, 12);
    [self.view addSubview:self.textView];

    self.log = [NSMutableString string];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"重新检测" style:UIBarButtonItemStylePlain target:self action:@selector(run)];

    [self run];
}

- (void)append:(NSString *)line {
    [self.log appendFormat:@"%@\n", line ?: @""];
    self.textView.text = self.log;
    [self.textView scrollRangeToVisible:NSMakeRange(self.textView.text.length, 0)];
}

- (void)run {
    if (self.running) return;
    self.running = YES;
    [self.log setString:@""];
    NSString *version = [[NSBundle mainBundle] infoDictionary][@"CFBundleShortVersionString"] ?: @"?";
    NSString *build = [[NSBundle mainBundle] infoDictionary][@"CFBundleVersion"] ?: @"?";
    NSString *mode = [[KLStore shared] stringForKey:@"bangumiMode" defaultValue:@"official"];
    NSString *custom = [[KLStore shared] stringForKey:@"bangumiCustomBase" defaultValue:@""];
    [self append:[NSString stringWithFormat:@"KazumiLite %@ (%@)  网络诊断", version, build]];
    [self append:[NSString stringWithFormat:@"Bangumi 线路: %@%@", mode, custom.length ? [NSString stringWithFormat:@" (%@)", custom] : @""]];
    [self append:[NSString stringWithFormat:@"时间: %@", [NSDate date]]];
    [self append:@"------------------------------"];

    // resolve hosts first (synchronous, fast)
    for (NSString *host in @[@"api.bgm.tv", @"next.bgm.tv", @"gitee.com", @"raw.githubusercontent.com"]) {
        [self append:[NSString stringWithFormat:@"DNS %@ -> %@", host, [self resolveHost:host]]];
    }
    [self append:@"------------------------------"];

    NSDictionary *body = @{@"keyword": @"", @"sort": @"heat", @"filter": @{@"type": @[@2], @"nsfw": @NO}};
    NSDictionary *bangumiHeaders = @{@"Accept": @"application/json"};
    NSArray *tests = @[
        @{@"name": @"Bangumi 官方搜索 POST api.bgm.tv", @"url": @"https://api.bgm.tv/v0/search/subjects?limit=1&offset=0", @"method": @"POST", @"body": body, @"headers": bangumiHeaders},
        @{@"name": @"Bangumi 时间表 GET next.bgm.tv", @"url": @"https://next.bgm.tv/p1/calendar", @"method": @"GET"},
        @{@"name": @"Bangumi 热门 GET next.bgm.tv", @"url": @"https://next.bgm.tv/p1/trending/subjects?type=2&limit=1&offset=0", @"method": @"GET"},
        @{@"name": @"更新清单 GET gitee raw", @"url": @"https://gitee.com/jyz2574461147/kazumi-lite/raw/main/update.json", @"method": @"GET"},
        @{@"name": @"更新清单 GET github raw", @"url": @"https://raw.githubusercontent.com/Daniel123999/KazumiLite/main/update.json", @"method": @"GET"},
        @{@"name": @"下载站 GET gitee release", @"url": @"https://gitee.com/jyz2574461147/kazumi-lite/releases/download/v1.0.1/KazumiLite.ipa", @"method": @"HEAD"}
    ];
    self.tests = tests;
    self.testIndex = 0;
    [self runNextTest];
}

- (NSString *)resolveHost:(NSString *)host {
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *result = NULL;
    NSDate *start = [NSDate date];
    int rc = getaddrinfo(host.UTF8String, "443", &hints, &result);
    NSTimeInterval ms = -[start timeIntervalSinceNow] * 1000.0;
    if (rc != 0 || !result) {
        return [NSString stringWithFormat:@"失败 (%s, %.0fms)", gai_strerror(rc), ms];
    }
    NSMutableArray *ips = [NSMutableArray array];
    for (struct addrinfo *p = result; p && ips.count < 3; p = p->ai_next) {
        char buf[INET6_ADDRSTRLEN] = {0};
        if (p->ai_family == AF_INET) {
            struct sockaddr_in *sin = (struct sockaddr_in *)p->ai_addr;
            inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf));
        } else if (p->ai_family == AF_INET6) {
            struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)p->ai_addr;
            inet_ntop(AF_INET6, &sin6->sin6_addr, buf, sizeof(buf));
        }
        if (buf[0]) [ips addObject:[NSString stringWithUTF8String:buf]];
    }
    freeaddrinfo(result);
    return [NSString stringWithFormat:@"%@ (%.0fms)", [ips componentsJoinedByString:@", "], ms];
}

- (void)runNextTest {
    if (self.testIndex >= (NSInteger)self.tests.count) {
        [self append:@"------------------------------"];
        [self append:@"诊断完成。可截图或复制本页内容反馈。"];
        self.running = NO;
        return;
    }
    NSDictionary *test = self.tests[self.testIndex++];
    NSString *name = test[@"name"];
    NSString *url = test[@"url"];
    NSString *method = test[@"method"] ?: @"GET";
    [self append:[NSString stringWithFormat:@"→ %@", name]];
    NSDate *start = [NSDate date];
    __weak typeof(self) weakSelf = self;
    KLHttpCompletion handler = ^(id json, NSData *data, NSHTTPURLResponse *response, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        NSTimeInterval ms = -[start timeIntervalSinceNow] * 1000.0;
        if (error) {
            [strongSelf append:[NSString stringWithFormat:@"   ✗ %@ (%ld) %.0fms %@", error.domain, (long)error.code, ms, error.localizedDescription ?: @""]];
        } else {
            NSString *preview = @"";
            if ([json isKindOfClass:[NSDictionary class]]) {
                NSArray *keys = [json allKeys];
                preview = [NSString stringWithFormat:@" keys=%@", [[keys subarrayWithRange:NSMakeRange(0, MIN(4, keys.count))] componentsJoinedByString:@","]];
            } else if ([json isKindOfClass:[NSArray class]]) {
                preview = [NSString stringWithFormat:@" items=%lu", (unsigned long)[(NSArray *)json count]];
            }
            [strongSelf append:[NSString stringWithFormat:@"   ✓ HTTP %ld %.0fms bytes=%lu%@", (long)response.statusCode, ms, (unsigned long)data.length, preview]];
        }
        [strongSelf runNextTest];
    };

    if ([method isEqualToString:@"POST"]) {
        [KLHttp POSTJSON:url headers:test[@"headers"] body:test[@"body"] completion:handler];
    } else if ([method isEqualToString:@"HEAD"]) {
        // Use a range GET to avoid downloading the whole IPA.
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
        req.HTTPMethod = @"GET";
        req.timeoutInterval = 15;
        [req setValue:@"bytes=0-1023" forHTTPHeaderField:@"Range"];
        [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            handler(nil, data, (NSHTTPURLResponse *)response, error);
        }] resume];
    } else {
        [KLHttp GET:url headers:test[@"headers"] completion:handler];
    }
}

@end
