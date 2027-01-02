#import "NotifyHomeViewController.h"
#import "NotifyLocalization.h"
#import "Bridge.h"
#import <pthread.h>
#import <unistd.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <mach-o/dyld.h>
#import <WebKit/WebKit.h>
#import <QuartzCore/QuartzCore.h>

extern int kernel_run(void (*hook)(void));
extern int inject_bootstrap(void);
extern int rl_keepalive(void);
extern void start_notif_to_island(void);
extern void stop_notif_to_island(void);
extern bool notif_to_island_is_running(void);
extern double g_inj_latest;
extern int g_inj_ready;
extern int g_inj_livecontainer;
extern int N2IRuntimeServerStart(unsigned short port);
extern NSString *N2IRuntimeServerLocalIP(void);
extern bool n2i_is_jinsb_running(void);
#import "KeepRunning.h"
extern int g_inj_need_respring;

NSString *const AppLogDidChange = @"NotifyToislandAppLogDidChange";
static NSString *const NTHideConnectionReminderKey = @"NTHideConnectionReminder";
static NSMutableString *gLog;
static pthread_mutex_t gLogLock = PTHREAD_MUTEX_INITIALIZER;

static BOOL N2IInLiveContainer(void) {
    extern const struct mach_header_64 _mh_execute_header;
    const struct mach_header *first = _dyld_get_image_header(0);
    return first && (const void *)first != (const void *)&_mh_execute_header;
}

static BOOL app_log_is_legacy_tweak_line(const char *line) {
    if (!line) return NO;
    NSString *text = [NSString stringWithUTF8String:line];
    if (!text.length) return NO;
    static NSArray<NSString *> *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[
            @"tweak.com.34306.fbpluslite",
            @"tweak.com.34306.tiktoklite",
            @"tweak.com.34306.xlite",
            @"tweak.com.34306.youtubelite",
            @"com.34306.fbpluslite",
            @"com.34306.tiktoklite",
            @"com.34306.xlite",
            @"com.34306.youtubelite",
            @"fbpluslite",
            @"tiktoklite",
            @"xlite",
            @"youtubelite"
        ];
    });
    for (NSString *key in keys) if ([text containsString:key]) return YES;
    return NO;
}

static void app_log_clean_file(NSString *path) {
    NSString *old = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!old.length) return;
    NSMutableArray<NSString *> *kept = [NSMutableArray array];
    for (NSString *line in [old componentsSeparatedByString:@"\n"]) {
        if (!app_log_is_legacy_tweak_line(line.UTF8String)) [kept addObject:line];
    }
    NSString *clean = [kept componentsJoinedByString:@"\n"];
    if (![clean isEqualToString:old]) [clean writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}


// 终端日志格式化：加时间戳；把 jinsb 的英文标签/句子换成我们自己的中文描述（更详细）。
static NSString *N2ILogLocalize(NSString *line) {
    static NSArray<NSArray<NSString *> *> *pairs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        pairs = @[
            @[@"[INJ] ", @"[注入] "], @[@"[K] ", @"[内核] "], @[@"[BRIDGE] ", @"[桥接] "],
            @[@"[HOOK] ", @"[Hook] "], @[@"[TWEAK] ", @"[插件] "], @[@"[PUMP] ", @"[通道] "],
            @[@"[KEEP] ", @"[保活] "], @[@"[APP] ", @"[应用] "], @[@"[ERROR] ", @"[错误] "],
            @[@"[N2I] ", @"[灵动岛] "],
            @[@"kernel read/write ready (slide ", @"内核读写就绪 · KASLR slide "],
            @[@"read-write sandbox extensions:", @"沙盒读写扩展数量:"],
            @[@"this app runs as arm64 subtype ", @"本 App 运行架构: arm64 subtype "],
            @[@"offsets found on the device:", @"设备实测 offsets:"],
            @[@"the lock was held for ", @"持锁耗时 "],
            @[@"borrowing SpringBoard thread ", @"借用 SpringBoard 线程 "],
            @[@"exception ports of that thread point to this app", @"该线程异常端口已指向本 App"],
            @[@"first exception received", @"捕获首条异常"],
            @[@"getpid() inside SpringBoard:", @"SpringBoard 内 getpid:"],
            @[@"pump on the main queue works", @"主队列通道可用"],
            @[@"second pump (background queue) works; main thread port in SpringBoard", @"后台队列通道可用 · SpringBoard 主线程端口"],
            @[@"SpringBoard's Mach services:", @"SpringBoard 的 Mach 服务:"],
            @[@"main thread exception port installed - bootstrap complete", @"SpringBoard 主线程异常端口已安装 · 注入完成"],
            @[@"SpringBoard call channel ready", @"SpringBoard 调用通道就绪"],
            @[@"kernel session closed", @"内核会话关闭"],
            @[@"models of the session removed", @"已清理内核模型"],
            @[@"class references", @"类引用"],
            @[@"keep-alive: protection against being ended in the background -> granted", @"后台保活: 防系统终止保护 已获得"],
            @[@"keep-alive: RunningBoard assertion", @"后台保活: RunningBoard assertion"],
            @[@"keep-alive: BKSProcessAssertion -> held by SpringBoard", @"后台保活: BKSProcessAssertion 由 SpringBoard 持有"],
            @[@"background assertion unavailable; keep app open", @"后台保活不可用，请保持 App 在前台"],
            @[@"notification route active", @"通知路由已启动"],
            @[@"dead-man switch armed: SpringBoard opens the gate by itself 4 s after this app stops answering", @"看门狗已布防：App 失联 4 秒后 SpringBoard 自动撤销 hook"],
            @[@"hooked (types ", @"hook 已安装 (签名 "],
            @[@" writes: ", @" 次写入: "],
        ];
    });
    NSString *out = line;
    for (NSArray<NSString *> *p in pairs) out = [out stringByReplacingOccurrencesOfString:p[0] withString:p[1]];
    struct timeval tv; gettimeofday(&tv, NULL); struct tm tm; localtime_r(&tv.tv_sec, &tm);
    return [NSString stringWithFormat:@"%02d:%02d:%02d.%03d  %@", tm.tm_hour, tm.tm_min, tm.tm_sec, (int)(tv.tv_usec / 1000), out];
}

void app_log(const char *line) {
    if (!line || app_log_is_legacy_tweak_line(line)) return;
    pthread_mutex_lock(&gLogLock);
    if (!gLog) gLog = [NSMutableString string];
    NSString *formatted = N2ILogLocalize([NSString stringWithUTF8String:line] ?: @"(log encoding error)");
    [gLog appendFormat:@"%@\n", formatted];
    if (gLog.length > 180000) [gLog deleteCharactersInRange:NSMakeRange(0, gLog.length - 140000)];
    pthread_mutex_unlock(&gLogLock);
    NSLog(@"[NotifyToisland] %s", line);
    { static FILE *f; if (!f) { NSString *pp = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"n2i.log"]; app_log_clean_file(pp); f = fopen(pp.UTF8String, "a"); } if (f) { fprintf(f, "%s\n", formatted.UTF8String); fflush(f); } }
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:AppLogDidChange object:nil];
    });
}

static NSString *app_log_text(void) {
    pthread_mutex_lock(&gLogLock);
    NSString *text = [gLog copy] ?: @"";
    pthread_mutex_unlock(&gLogLock);
    return text;
}

static NSString *NTMachineIdentifier(void) {
    char machine[128] = {0};
    size_t length = sizeof(machine) - 1;
    if (sysctlbyname("hw.machine", machine, &length, NULL, 0) == 0 && length > 0) {
        machine[length] = '\0';
        NSString *value = [NSString stringWithUTF8String:machine];
        if (value.length) return value;
    }
    return UIDevice.currentDevice.model ?: @"unknown";
}

static NSString *NTDeviceName(NSString *machine) {
    static NSDictionary<NSString *, NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @{
            @"iPhone15,2": @"iPhone 14 Pro",
            @"iPhone15,3": @"iPhone 14 Pro Max",
            @"iPhone15,4": @"iPhone 15",
            @"iPhone15,5": @"iPhone 15 Plus",
            @"iPhone16,1": @"iPhone 15 Pro",
            @"iPhone16,2": @"iPhone 15 Pro Max",
            @"iPhone17,1": @"iPhone 16 Pro",
            @"iPhone17,2": @"iPhone 16 Pro Max",
            @"iPhone17,3": @"iPhone 16",
            @"iPhone17,4": @"iPhone 16 Plus",
            @"iPhone18,1": @"iPhone 17 Pro",
            @"iPhone18,2": @"iPhone 17 Pro Max",
            @"iPhone18,3": @"iPhone 17",
            @"iPhone18,4": @"iPhone Air",
            @"iPhone19,4": @"双屏 iPhone",
        };
    });
    NSString *known = names[machine];
    if (known.length) return known;
    NSString *localized = UIDevice.currentDevice.localizedModel;
    return localized.length ? localized : @"未知设备";
}

static BOOL NTDeviceSupportsDynamicIsland(NSString *machine) {
    static NSSet<NSString *> *supported;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        supported = [NSSet setWithObjects:
            @"iPhone15,2", @"iPhone15,3", @"iPhone15,4", @"iPhone15,5",
            @"iPhone16,1", @"iPhone16,2",
            @"iPhone17,1", @"iPhone17,2", @"iPhone17,3", @"iPhone17,4",
            @"iPhone18,1", @"iPhone18,2", @"iPhone18,3", @"iPhone18,4",
            @"iPhone19,4", nil];
    });
    return [supported containsObject:machine];
}

void notify_bootstrap_hook(void) {
    int result = inject_bootstrap();
    app_log(result == 2 ? "[INJ] target threads armed" : result ? "[INJ] bootstrap failed" : "[INJ] SpringBoard call channel ready");
}


// ---- NeoSpring respring (from jinsb Respring.m / respring.html, GPL-3.0) -------------
// 当 jinsb 的 SpringBoard Mach service 全部被占满（“no unused SpringBoard service”）时，
// 沙盒不允许直接 kill SpringBoard —— 改用 WebKit 的 NeoSpring 页面把 SpringBoard 顶到重启。
static NSString *n2i_respring_html(void) {
    static NSString *html; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSData *d = [[NSData alloc] initWithBase64EncodedString:@"PCFET0NUWVBFIGh0bWw+CjwhLS0KICBTUERYLUxpY2Vuc2UtSWRlbnRpZmllcjogR1BMLTMuMC1vbmx5CiAgV2ViS2l0ICJOZW9TcHJpbmciIHJlc3ByaW5nIHBhZ2U6IGEgc3RhY2sgb2YgYmx1cnJlZCwgM0QtdHJhbnNmb3JtZWQgbGF5ZXJzIHRoYXQgdGhlIHJlbmRlciBzZXJ2ZXIgY2Fubm90IGNvbXBvc2l0ZSwKICB3aGljaCByZXN0YXJ0cyBTcHJpbmdCb2FyZC4KICBUYWtlbiBmcm9tIEdlc3RhbHRYIChodHRwczovL2dpdGh1Yi5jb20vaHVhbWkxMzE0L0dlc3RhbHRYLCBHZXN0YWx0WC9OZW9TcHJpbmdWaWV3LnN3aWZ0LCBHUEwtMy4wKSwgd2hpY2ggYWRhcHRlZCBpdAogIGZyb20gTm91dmJvcm5lL0tldGFtaW5lIChHUEwtMy4wKS4gT3JpZ2luYWwgV2ViS2l0IHRlY2huaXF1ZTogbmVvbm1vZGRlcjEyMzsgU3dpZnQgaW1wbGVtZW50YXRpb246IHNrYWR6MTA4OwogIE5lb1NwcmluZyBwcm9qZWN0OiBodHRwczovL2dpdGh1Yi5jb20vcm9vb290ZGV2L25lb3NwcmluZy4KLS0+CjxodG1sPgogIDxoZWFkPjxtZXRhIG5hbWU9InZpZXdwb3J0IiBjb250ZW50PSJ3aWR0aD1kZXZpY2Utd2lkdGgsaW5pdGlhbC1zY2FsZT0xIj48c3R5bGU+aHRtbCxib2R5e21hcmdpbjowO3dpZHRoOjEwMCU7aGVpZ2h0OjEwMCU7b3ZlcmZsb3c6aGlkZGVuO2JhY2tncm91bmQ6IzAwMH1pZnJhbWV7cG9zaXRpb246Zml4ZWQ7aW5zZXQ6MDt3aWR0aDoxMDAlO2hlaWdodDoxMDAlO2JvcmRlcjowfTwvc3R5bGU+PC9oZWFkPgogIDxib2R5PgogICAgPGlmcmFtZSBpZD0iZnJhbWUiIHNyY2RvYz0iIiBzYW5kYm94PSJhbGxvdy1mb3JtcyBhbGxvdy1tb2RhbHMgYWxsb3ctb3JpZW50YXRpb24tbG9jayBhbGxvdy1wb2ludGVyLWxvY2sgYWxsb3ctcG9wdXBzIGFsbG93LXByZXNlbnRhdGlvbiBhbGxvdy1zY3JpcHRzIj48L2lmcmFtZT4KICAgIDxzY3JpcHQ+CiAgICAgIGNvbnN0IGZyYW1lID0gZG9jdW1lbnQuZ2V0RWxlbWVudEJ5SWQoJ2ZyYW1lJyk7CiAgICAgIGNvbnN0IHBheWxvYWQgPSBgCiAgICAgICAgPGh0bWw+CiAgICAgICAgICA8Ym9keT4KICAgICAgICAgICAgPHNjcmlwdD4KICAgICAgICAgICAgICBjb25zdCBjb250YWluZXIgPSBkb2N1bWVudC5jcmVhdGVFbGVtZW50KCdkaXYnKTsKICAgICAgICAgICAgICBjb250YWluZXIuc3R5bGUuY3NzVGV4dCA9ICdwZXJzcGVjdGl2ZTogMXB4OyBwZXJzcGVjdGl2ZS1vcmlnaW46IDk5OTk5OTklIDk5OTk5OTklOyc7CiAgICAgICAgICAgICAgZG9jdW1lbnQuYm9keS5hcHBlbmRDaGlsZChjb250YWluZXIpOwoKICAgICAgICAgICAgICBmb3IgKGxldCBpID0gMDsgaSA8IDUwMDsgaSsrKSB7CiAgICAgICAgICAgICAgICBjb25zdCBsYXllciA9IGRvY3VtZW50LmNyZWF0ZUVsZW1lbnQoJ2RpdicpOwogICAgICAgICAgICAgICAgbGF5ZXIuc3R5bGUuY3NzVGV4dCA9ICdwb3NpdGlvbjogYWJzb2x1dGU7IHdpZHRoOiAxMDB2dzsgaGVpZ2h0OiAxMDB2aDsgYmFja2Ryb3AtZmlsdGVyOiBibHVyKDEwMHB4KTsgLXdlYmtpdC1iYWNrZHJvcC1maWx0ZXI6IGJsdXIoMTAwcHgpOyB0cmFuc2Zvcm06IHRyYW5zbGF0ZTNkKDEwMDAwMHB4LCAxMDAwMDBweCwgJyArIGkgKyAncHgpIHJvdGF0ZVkoOTBkZWcpOyc7CiAgICAgICAgICAgICAgICBjb250YWluZXIuYXBwZW5kQ2hpbGQobGF5ZXIpOwogICAgICAgICAgICAgIH0KCiAgICAgICAgICAgICAgc2V0SW50ZXJ2YWwoKCkgPT4gewogICAgICAgICAgICAgICAgdHJ5IHsKICAgICAgICAgICAgICAgICAgaWYgKHR5cGVvZiBuYXZpZ2F0b3Iuc2hhcmUgPT09ICdmdW5jdGlvbicpIHsKICAgICAgICAgICAgICAgICAgICBuYXZpZ2F0b3Iuc2hhcmUoeyB0aXRsZTogJ1InLCB0ZXh0OiAnUicucmVwZWF0KDEwMDAwMCkgfSkuY2F0Y2goKCkgPT4ge30pOwogICAgICAgICAgICAgICAgICB9CiAgICAgICAgICAgICAgICB9IGNhdGNoIChfKSB7fQogICAgICAgICAgICAgICAgY29uc3QgYnl0ZXMgPSBuZXcgVWludDhBcnJheSgxMDI0ICogMTAyNCAqIDEwKTsKICAgICAgICAgICAgICAgIGNyeXB0by5nZXRSYW5kb21WYWx1ZXMoYnl0ZXMuc3ViYXJyYXkoMCwgNjU1MzYpKTsKICAgICAgICAgICAgICB9LCAwKTsKICAgICAgICAgICAgPFwvc2NyaXB0PgogICAgICAgICAgPC9ib2R5PgogICAgICAgIDwvaHRtbD4KICAgICAgYDsKICAgICAgbGV0IHN0YXJ0ZWQgPSBmYWxzZTsKICAgICAgbGV0IGdlbmVyYXRpb24gPSAwOwogICAgICB3aW5kb3cuc3RhcnROZW9TcHJpbmcgPSAoKSA9PiB7CiAgICAgICAgaWYgKHN0YXJ0ZWQpIHJldHVybiBmYWxzZTsKICAgICAgICBzdGFydGVkID0gdHJ1ZTsKICAgICAgICBjb25zdCBydW4gPSArK2dlbmVyYXRpb247CiAgICAgICAgcmVxdWVzdEFuaW1hdGlvbkZyYW1lKCgpID0+IHJlcXVlc3RBbmltYXRpb25GcmFtZSgoKSA9PiB7CiAgICAgICAgICBpZiAoc3RhcnRlZCAmJiBnZW5lcmF0aW9uID09PSBydW4pIGZyYW1lLnNyY2RvYyA9IHBheWxvYWQ7CiAgICAgICAgfSkpOwogICAgICAgIHJldHVybiB0cnVlOwogICAgICB9OwogICAgICB3aW5kb3cuc3RvcE5lb1NwcmluZyA9ICgpID0+IHsKICAgICAgICBzdGFydGVkID0gZmFsc2U7CiAgICAgICAgZ2VuZXJhdGlvbisrOwogICAgICAgIGZyYW1lLnNyY2RvYyA9ICcnOwogICAgICB9OwogICAgPC9zY3JpcHQ+CiAgPC9ib2R5Pgo8L2h0bWw+Cg==" options:0];
        html = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
    });
    return html;
}
@interface N2IRespringViewController : UIViewController <WKNavigationDelegate>
@property (nonatomic, strong) WKWebView *web;
@property (nonatomic, strong) UILabel *label;
@property (nonatomic, assign) BOOL loaded, requested, stopped;
@end
@implementation N2IRespringViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    WKWebViewConfiguration *cfg = [WKWebViewConfiguration new];
    cfg.defaultWebpagePreferences.allowsContentJavaScript = YES;
    cfg.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    self.web = [[WKWebView alloc] initWithFrame:self.view.bounds configuration:cfg];
    self.web.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.web.opaque = NO; self.web.backgroundColor = UIColor.blackColor; self.web.scrollView.backgroundColor = UIColor.blackColor;
    self.web.scrollView.scrollEnabled = NO; self.web.userInteractionEnabled = NO; self.web.navigationDelegate = self;
    [self.view addSubview:self.web];
    self.label = [UILabel new]; self.label.numberOfLines = 0; self.label.textAlignment = NSTextAlignmentCenter; self.label.textColor = UIColor.whiteColor;
    self.label.text = @"Refreshing SpringBoard…\nThe device may briefly return to the Lock Screen.";
    [self.view addSubview:self.label];
    self.label.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [self.label.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.label.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [self.label.widthAnchor constraintLessThanOrEqualToAnchor:self.view.widthAnchor constant:-64]]];
    NSString *html = n2i_respring_html();
    if (!html.length) { self.label.text = @"respring html missing."; return; }
    [self run:html attempt:1];
}
- (void)run:(NSString *)html attempt:(int)n {
    self.loaded = self.requested = NO; [self.web loadHTMLString:html baseURL:nil];
    __weak typeof(self) ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!ws || ws.stopped) return;
        if (n < 2) { [ws run:html attempt:n + 1]; return; }
        [ws stop]; ws.label.text = @"Respring did not finish.\nPlease try again.";
    });
}
- (void)viewDidLayoutSubviews { [super viewDidLayoutSubviews]; [self startIfReady]; }
- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation { self.loaded = YES; [self startIfReady]; }
- (void)startIfReady {
    if (!self.loaded || self.requested || self.stopped || !self.web.window || self.web.bounds.size.width <= 0 || self.web.bounds.size.height <= 0) return;
    self.requested = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.stopped || !self.web.window) return;
        [self.web setNeedsLayout]; [self.web layoutIfNeeded]; [CATransaction flush];
        [self.web evaluateJavaScript:@"window.startNeoSpring()" completionHandler:^(id r, NSError *e) { if (e && !self.stopped) self.label.text = @"Respring could not start."; }];
    });
}
- (void)stop { if (self.stopped) return; self.stopped = YES;
    [self.web evaluateJavaScript:@"window.stopNeoSpring && window.stopNeoSpring()" completionHandler:nil];
    [self.web loadHTMLString:@"" baseURL:nil];
}
- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView { if (!self.stopped) self.label.text = @"The web content process ended before SpringBoard restarted."; }
@end

@interface NotifyHomeViewController ()
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIView *statusDot;
@property (nonatomic, strong) UIButton *startButton;
@property (nonatomic, strong) UILabel *connectionHintLabel;
@property (nonatomic, strong) UITextView *logView;
@property (nonatomic) BOOL active;
@property (nonatomic) BOOL busy;
@property (nonatomic) BOOL connectionReminderPending;
@property (nonatomic) BOOL lcAlertShown;
@property (nonatomic) BOOL autoStarted;
@property (nonatomic) NSUInteger requestID;
- (void)n2i_presentRespring;
@end

@implementation NotifyHomeViewController

- (UIColor *)terminalGreen { return [UIColor colorWithRed:0.78 green:0.43 blue:0.55 alpha:1.0]; }
- (UIColor *)terminalMuted { return [UIColor colorWithRed:0.51 green:0.43 blue:0.46 alpha:1.0]; }
- (UIColor *)terminalSurface { return [UIColor colorWithRed:1.00 green:0.99 blue:0.99 alpha:1.0]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    self.view.backgroundColor = [UIColor colorWithRed:0.985 green:0.963 blue:0.970 alpha:1.0];
    [self buildUI];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refreshLog) name:AppLogDidChange object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(sceneDidActivate:) name:UISceneDidActivateNotification object:nil];
    if (g_rl_ready && notif_to_island_is_running()) [self setStatus:@"ACTIVE" active:YES busy:NO];
}

- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    keep_still_here();
    if (N2IInLiveContainer() && !self.lcAlertShown) { self.lcAlertShown = YES; [self n2i_showLiveContainerAlert]; }
    if ([NSProcessInfo.processInfo.arguments containsObject:@"n2iauto"] && !self.autoStarted && !g_rl_ready) {
        self.autoStarted = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ if (!g_rl_ready) [self startTapped]; });
    }
}

- (void)n2i_showLiveContainerAlert {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"无法在 LiveContainer 中运行"
        message:@"检测到本 App 正在 LiveContainer 里运行：LiveContainer 会把 App 转成 arm64 并套在别的进程里，内核注入无法工作。\n\n请用 全能签 / ESign / AltStore 等直接安装 IPA，签名时保留 arm64e。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
    UIViewController *presenter = self.tabBarController ?: self;
    [presenter presentViewController:alert animated:YES completion:nil];
}

- (void)sceneDidActivate:(NSNotification *)notification {
    (void)notification;
}

- (void)presentConnectionReminderIfNeeded_unused {
    if (!self.connectionReminderPending) return;
    UIViewController *presenter = self.tabBarController ?: self;
    UIWindowScene *scene = presenter.viewIfLoaded.window.windowScene;
    if (!scene || scene.activationState != UISceneActivationStateForegroundActive || presenter.presentedViewController) return;

    self.connectionReminderPending = NO;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NTLocalized(@"home.connected")
        message:NTLocalized(@"home.connectionReminder") preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NTLocalized(@"home.dontRemindAgain") style:UIAlertActionStyleDefault
        handler:^(__unused UIAlertAction *action) {
            [NSUserDefaults.standardUserDefaults setBool:YES forKey:NTHideConnectionReminderKey];
        }]];
    UIAlertAction *confirm = [UIAlertAction actionWithTitle:NTLocalized(@"common.confirm") style:UIAlertActionStyleDefault handler:nil];
    [alert addAction:confirm];
    alert.preferredAction = confirm;
    [presenter presentViewController:alert animated:YES completion:nil];
}

- (UIView *)makeDot:(UIColor *)color {
    UIView *dot = [UIView new];
    dot.translatesAutoresizingMaskIntoConstraints = NO;
    dot.backgroundColor = color;
    dot.layer.cornerRadius = 4;
    [NSLayoutConstraint activateConstraints:@[[dot.widthAnchor constraintEqualToConstant:8], [dot.heightAnchor constraintEqualToConstant:8]]];
    return dot;
}

- (UIView *)deviceInfoPanel {
    UIView *panel = [UIView new];
    panel.translatesAutoresizingMaskIntoConstraints = NO;
    panel.backgroundColor = [self terminalSurface];
    panel.layer.cornerRadius = 14;
    panel.layer.cornerCurve = kCACornerCurveContinuous;
    panel.layer.borderWidth = 1.0 / MAX(self.traitCollection.displayScale, 1.0);
    panel.layer.borderColor = [UIColor colorWithRed:0.91 green:0.85 blue:0.88 alpha:1.0].CGColor;

    UIStackView *stack = [UIStackView new];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 0;
    stack.layoutMarginsRelativeArrangement = YES;
    stack.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(8, 14, 8, 14);
    [panel addSubview:stack];

    UILabel *heading = [UILabel new];
    heading.text = NTLocalized(@"settings.device");
    heading.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightSemibold];
    heading.textColor = [self terminalMuted];
    [stack addArrangedSubview:heading];
    [stack setCustomSpacing:3 afterView:heading];

    NSString *machine = NTMachineIdentifier();
    NSString *device = NTDeviceName(machine);
    NSString *system = UIDevice.currentDevice.systemVersion ?: @"未知";
    NSString *version = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"未知";
    NSString *build = NSBundle.mainBundle.infoDictionary[@"CFBundleVersion"];
    NSString *appVersion = build.length ? [NSString stringWithFormat:@"v%@ (%@)", version, build]
                                        : [NSString stringWithFormat:@"v%@", version];
    NSOperatingSystemVersion minimum = { .majorVersion = 16, .minorVersion = 0, .patchVersion = 0 };
    BOOL osSupported = [NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:minimum];
    BOOL deviceSupported = NTDeviceSupportsDynamicIsland(machine);
    NSString *support;
    UIColor *supportColor;
    if (osSupported && deviceSupported) {
        support = NTLocalized(@"settings.supported");
        supportColor = [UIColor colorWithRed:0.20 green:0.55 blue:0.32 alpha:1.0];
    } else if (!osSupported) {
        support = NTLocalized(@"settings.support.os");
        supportColor = [UIColor colorWithRed:0.72 green:0.25 blue:0.25 alpha:1.0];
    } else {
        support = NTLocalized(@"settings.support.device");
        supportColor = [UIColor colorWithRed:0.72 green:0.25 blue:0.25 alpha:1.0];
    }
    NSArray<NSString *> *titles = @[
        NTLocalized(@"settings.appVersion"),
        NTLocalized(@"settings.systemVersion"),
        NTLocalized(@"settings.deviceModel"),
        NTLocalized(@"settings.support")
    ];
    NSArray<NSString *> *values = @[
        appVersion,
        system,
        [NSString stringWithFormat:@"%@ (%@)", device, machine],
        support
    ];
    for (NSUInteger i = 0; i < titles.count; i++) {
        UIView *row = [UIView new];
        UILabel *name = [UILabel new];
        name.text = titles[i];
        name.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
        name.textColor = [self terminalMuted];
        name.translatesAutoresizingMaskIntoConstraints = NO;
        UILabel *value = [UILabel new];
        value.text = values[i];
        value.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightMedium];
        value.textColor = i == 3 ? supportColor : [self terminalMuted];
        value.textAlignment = NSTextAlignmentRight;
        value.numberOfLines = 1;
        value.lineBreakMode = NSLineBreakByTruncatingMiddle;
        value.translatesAutoresizingMaskIntoConstraints = NO;
        [row addSubview:name];
        [row addSubview:value];
        [NSLayoutConstraint activateConstraints:@[
            [name.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
            [name.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [value.leadingAnchor constraintGreaterThanOrEqualToAnchor:name.trailingAnchor constant:10],
            [value.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
            [value.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            // Each row has a real intrinsic height.  Without this equality the
            // vertical stack distributes the panel's spare height over the
            // rows, leaving a large empty card and squeezing the log above it.
            [row.heightAnchor constraintEqualToConstant:28],
        ]];
        [stack addArrangedSubview:row];
    }
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:panel.topAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor],
    ]];
    return panel;
}

- (void)buildUI {
    UILabel *brand = [UILabel new];
    brand.translatesAutoresizingMaskIntoConstraints = NO;
    brand.text = @"NOTIFYTOISLAND";
    brand.font = [UIFont monospacedSystemFontOfSize:16 weight:UIFontWeightSemibold];
    brand.textColor = [UIColor colorWithRed:0.20 green:0.16 blue:0.18 alpha:1.0];
    [self.view addSubview:brand];

    UILabel *version = [UILabel new];
    version.translatesAutoresizingMaskIntoConstraints = NO;
    NSString *versionText = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"?";
    version.text = [NSString stringWithFormat:@"v%@", versionText];
    version.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightMedium];
    version.textColor = [self terminalMuted];
    [self.view addSubview:version];

    UIView *terminal = [UIView new];
    terminal.translatesAutoresizingMaskIntoConstraints = NO;
    terminal.backgroundColor = [self terminalSurface];
    terminal.layer.cornerRadius = 14;
    terminal.layer.cornerCurve = kCACornerCurveContinuous;
    terminal.layer.borderWidth = 1.0 / MAX(self.traitCollection.displayScale, 1.0);
    terminal.layer.borderColor = [UIColor colorWithRed:0.91 green:0.85 blue:0.88 alpha:1.0].CGColor;
    [self.view addSubview:terminal];

    UIView *chrome = [UIView new];
    chrome.translatesAutoresizingMaskIntoConstraints = NO;
    [terminal addSubview:chrome];
    UIStackView *dots = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self makeDot:[UIColor colorWithRed:0.80 green:0.35 blue:0.31 alpha:0.8]],
        [self makeDot:[UIColor colorWithRed:0.78 green:0.62 blue:0.30 alpha:0.8]],
        [self makeDot:[UIColor colorWithRed:0.78 green:0.43 blue:0.55 alpha:0.85]],
    ]];
    dots.translatesAutoresizingMaskIntoConstraints = NO;
    dots.axis = UILayoutConstraintAxisHorizontal;
    dots.spacing = 6;
    [chrome addSubview:dots];

    UILabel *windowTitle = [UILabel new];
    windowTitle.translatesAutoresizingMaskIntoConstraints = NO;
    windowTitle.text = @"springboard — session";
    windowTitle.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    windowTitle.textColor = [self terminalMuted];
    [chrome addSubview:windowTitle];

    self.statusDot = [self makeDot:[UIColor colorWithRed:0.78 green:0.66 blue:0.70 alpha:1.0]];
    [chrome addSubview:self.statusDot];
    self.statusLabel = [UILabel new];
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusLabel.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightSemibold];
    self.statusLabel.textColor = [self terminalMuted];
    self.statusLabel.textAlignment = NSTextAlignmentRight;
    [chrome addSubview:self.statusLabel];

    self.logView = [UITextView new];
    self.logView.translatesAutoresizingMaskIntoConstraints = NO;
    self.logView.backgroundColor = UIColor.clearColor;
    self.logView.textColor = [self terminalGreen];
    self.logView.tintColor = [self terminalGreen];
    self.logView.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    self.logView.editable = NO;
    self.logView.selectable = NO;
    self.logView.scrollEnabled = YES;
    self.logView.textContainerInset = UIEdgeInsetsMake(14, 12, 14, 12);
    self.logView.text = @"> notifytoisland --status\nbridge    idle\nroute     waiting\n\n> _";
    [terminal addSubview:self.logView];

    self.startButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.startButton.translatesAutoresizingMaskIntoConstraints = NO;
    UIButtonConfiguration *buttonStyle = [UIButtonConfiguration filledButtonConfiguration];
    buttonStyle.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    buttonStyle.imagePadding = 10;
    buttonStyle.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey,id> *(NSDictionary<NSAttributedStringKey,id> *attributes) {
        NSMutableDictionary *result = [attributes mutableCopy];
        result[NSFontAttributeName] = [UIFont monospacedSystemFontOfSize:14 weight:UIFontWeightBold];
        result[NSKernAttributeName] = @1.4;
        return result;
    };
    self.startButton.configuration = buttonStyle;
    [self.startButton addTarget:self action:@selector(primaryTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.startButton];

    self.connectionHintLabel = [UILabel new];
    self.connectionHintLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.connectionHintLabel.text = NTLocalized(@"home.keepForeground");
    self.connectionHintLabel.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightMedium];
    self.connectionHintLabel.textColor = [UIColor colorWithRed:0.72 green:0.42 blue:0.24 alpha:1.0];
    self.connectionHintLabel.textAlignment = NSTextAlignmentCenter;
    self.connectionHintLabel.numberOfLines = 1;
    self.connectionHintLabel.adjustsFontSizeToFitWidth = YES;
    self.connectionHintLabel.minimumScaleFactor = 0.8;
    self.connectionHintLabel.hidden = YES;
    [self.view addSubview:self.connectionHintLabel];

    UIView *deviceInfo = [self deviceInfoPanel];
    [self.view addSubview:deviceInfo];

    [NSLayoutConstraint activateConstraints:@[
        [brand.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:14],
        [brand.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [version.centerYAnchor constraintEqualToAnchor:brand.centerYAnchor],
        [version.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
        [terminal.topAnchor constraintEqualToAnchor:brand.bottomAnchor constant:18],
        [terminal.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [terminal.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [terminal.bottomAnchor constraintEqualToAnchor:deviceInfo.topAnchor constant:-12],
        [terminal.heightAnchor constraintGreaterThanOrEqualToConstant:180],
        [chrome.topAnchor constraintEqualToAnchor:terminal.topAnchor constant:12],
        [chrome.leadingAnchor constraintEqualToAnchor:terminal.leadingAnchor constant:14],
        [chrome.trailingAnchor constraintEqualToAnchor:terminal.trailingAnchor constant:-14],
        [chrome.heightAnchor constraintEqualToConstant:22],
        [dots.leadingAnchor constraintEqualToAnchor:chrome.leadingAnchor],
        [dots.centerYAnchor constraintEqualToAnchor:chrome.centerYAnchor],
        [windowTitle.leadingAnchor constraintEqualToAnchor:dots.trailingAnchor constant:12],
        [windowTitle.centerYAnchor constraintEqualToAnchor:chrome.centerYAnchor],
        [self.statusLabel.trailingAnchor constraintEqualToAnchor:chrome.trailingAnchor],
        [self.statusLabel.centerYAnchor constraintEqualToAnchor:chrome.centerYAnchor],
        [self.statusDot.trailingAnchor constraintEqualToAnchor:self.statusLabel.leadingAnchor constant:-7],
        [self.statusDot.centerYAnchor constraintEqualToAnchor:chrome.centerYAnchor],
        [self.logView.topAnchor constraintEqualToAnchor:chrome.bottomAnchor constant:6],
        [self.logView.leadingAnchor constraintEqualToAnchor:terminal.leadingAnchor constant:4],
        [self.logView.trailingAnchor constraintEqualToAnchor:terminal.trailingAnchor constant:-4],
        [self.logView.bottomAnchor constraintEqualToAnchor:terminal.bottomAnchor constant:-6],
        [self.startButton.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [self.startButton.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
        [self.startButton.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-12],
        [self.startButton.heightAnchor constraintEqualToConstant:56],
        [deviceInfo.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [deviceInfo.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
        [deviceInfo.bottomAnchor constraintEqualToAnchor:self.connectionHintLabel.topAnchor constant:-8],
        [self.connectionHintLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:24],
        [self.connectionHintLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-24],
        [self.connectionHintLabel.bottomAnchor constraintEqualToAnchor:self.startButton.topAnchor constant:-7],
    ]];
    [self setStatus:@"STANDBY" active:NO busy:NO];
    [self refreshLog];
}

- (void)setStatus:(NSString *)text active:(BOOL)active busy:(BOOL)busy {
    self.active = active;
    self.busy = busy;
    self.statusLabel.text = text;
    self.statusDot.backgroundColor = busy ? [UIColor colorWithRed:0.82 green:0.58 blue:0.38 alpha:1.0] : active ? [self terminalGreen] : [UIColor colorWithRed:0.78 green:0.66 blue:0.70 alpha:1.0];
    UIButtonConfiguration *configuration = self.startButton.configuration;
    configuration.title = busy ? text : active ? @"STOP" : @"START";
    configuration.showsActivityIndicator = busy && !active;
    configuration.image = busy ? nil : [UIImage systemImageNamed:active ? @"stop.fill" : @"play.fill"];
    configuration.baseBackgroundColor = active ? [UIColor colorWithRed:0.63 green:0.30 blue:0.41 alpha:1.0] : [self terminalGreen];
    configuration.baseForegroundColor = [UIColor colorWithRed:0.28 green:0.13 blue:0.19 alpha:1.0];
    self.startButton.configuration = configuration;
    // UIKit dims both the title and spinner when a filled button is disabled.
    self.startButton.userInteractionEnabled = !busy;
    if (busy) self.startButton.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
    else self.startButton.accessibilityTraits &= ~UIAccessibilityTraitNotEnabled;
}

- (void)primaryTapped {
    if (self.busy) return;
    if (self.active) { [self stopTapped]; return; }
    [self startTapped];
}

- (void)startTapped {
    NSUInteger rid = ++self.requestID;
    keep_injecting(YES);
    self.connectionHintLabel.hidden = NO;
    [self setStatus:@"CONNECTING" active:NO busy:YES];
    app_log("[APP] 开启过程中请不要将 APP 切换到后台，如果遇到设备注销或重启，请多试几次");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        g_inj_latest = CFAbsoluteTimeGetCurrent() + 180.0;   // 手动 START 给足时间（上次注入后 SB 会多一个线程，等待可到 ~60s）
        int result = kernel_run(notify_bootstrap_hook);
        g_inj_latest = 0;
        BOOL ready = result == 0 && g_inj_ready && rl_start() == 0;
        if (ready) {
            int held = rl_keepalive();
            app_log(held ? "[INJ] app background assertion granted" : "[INJ] background assertion unavailable; keep app open");
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (rid != self.requestID) return;
            if (!ready) {
                app_log("[ERROR] SpringBoard bridge unavailable");
                self.connectionHintLabel.hidden = YES;
                [self setStatus:@"FAILED" active:NO busy:NO];
                if (g_inj_livecontainer || N2IInLiveContainer()) { [self n2i_showLiveContainerAlert]; }
                if (g_inj_need_respring) {
                    g_inj_need_respring = 0;
                    app_log("[INJ] SpringBoard services exhausted -> auto respring");
                    [self n2i_presentRespring];
                }
                return;
            }
            start_notif_to_island();
            keep_injected();
            if ([NSProcessInfo.processInfo.arguments containsObject:@"n2irb"]) {
                int r = N2IRuntimeServerStart(8765);
                app_log(r == 0 ? "[APP] n2irb: runtime browser started on 8765" : "[APP] n2irb: runtime browser failed");
                if (r == 0) { NSString *ip = N2IRuntimeServerLocalIP(); if (ip.length) app_log([NSString stringWithFormat:@"[APP] runtime browser: http://%@:8765/", ip].UTF8String); }
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ keep_settled(); });
            if (n2i_is_jinsb_running()) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"检测到 jinsb 正在运行"
                        message:@"jinsb 和本 App 都会往同一个 SpringBoard 注入引擎，同时运行容易冲突（SpringBoard / 设备重启）。\n\n建议只保留一个在用：先把 jinsb 完全退出，或在这里点 STOP 停掉本 App 的注入。"
                        preferredStyle:UIAlertControllerStyleAlert];
                    [a addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
                    UIViewController *p = self.tabBarController ?: self;
                    [p presentViewController:a animated:YES completion:nil];
                });
            }
            app_log("[N2I] notification route active");
            self.connectionHintLabel.hidden = YES;
            [self setStatus:@"ACTIVE" active:YES busy:NO];
            [self refreshLog];
        });
    });
}

- (void)n2i_presentRespring {
    N2IRespringViewController *vc = [N2IRespringViewController new];
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)stopTapped {
    NSUInteger rid = ++self.requestID;
    keep_stopping();
    self.connectionReminderPending = NO;
    self.connectionHintLabel.hidden = YES;
    if (!g_rl_ready) { [self setStatus:@"STANDBY" active:NO busy:NO]; return; }
    stop_notif_to_island();
    [self setStatus:@"STOPPING" active:YES busy:YES];
    dispatch_async(rl_tweak_queue(), ^{
        for (int i = 0; i < 50 && notif_to_island_is_running(); i++) usleep(100000);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (rid == self.requestID) {
                app_log("[N2I] native banner route restored");
                [self setStatus:@"STANDBY" active:NO busy:NO];
                [self refreshLog];
            }
        });
    });
}

- (void)refreshLog {
    NSString *text = app_log_text();
    if (text.length == 0) text = @"> notifytoisland --status\nbridge    idle\nroute     waiting\n\n> _";
    self.logView.text = text;
    [self.logView scrollRangeToVisible:NSMakeRange(text.length, 0)];
}

@end
