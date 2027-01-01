#import "NotifyOtherViewController.h"
#import "NotifyLocalization.h"

extern int N2IRuntimeServerStart(unsigned short port);
extern void N2IRuntimeServerStop(void);
extern BOOL N2IRuntimeServerIsRunning(void);
extern unsigned short N2IRuntimeServerPort(void);
extern NSString *N2IRuntimeServerLocalIP(void);
extern int g_rl_ready;

static NSString *const kRBSwitchKey = @"N2IRuntimeBrowserEnabled";

@implementation NotifyOtherViewController {
    UISwitch *_rbSwitch;
    UILabel *_rbStatus;
}

- (UIColor *)green { return [UIColor colorWithRed:0.78 green:0.43 blue:0.55 alpha:1.0]; }
- (UIColor *)muted { return [UIColor colorWithRed:0.51 green:0.43 blue:0.46 alpha:1.0]; }
- (UIColor *)surface { return [UIColor colorWithRed:1.00 green:0.99 blue:0.99 alpha:1.0]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    self.view.backgroundColor = [UIColor colorWithRed:0.985 green:0.963 blue:0.970 alpha:1.0];

    UILabel *heading = [UILabel new];
    heading.translatesAutoresizingMaskIntoConstraints = NO;
    heading.text = @"其它功能";
    heading.font = [UIFont systemFontOfSize:28 weight:UIFontWeightSemibold];
    heading.textColor = [UIColor colorWithRed:0.20 green:0.16 blue:0.18 alpha:1.0];
    [self.view addSubview:heading];

    UIView *card = [UIView new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = self.surface;
    card.layer.cornerRadius = 18;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.layer.borderWidth = 1.0 / MAX(self.traitCollection.displayScale, 1.0);
    card.layer.borderColor = [UIColor colorWithRed:0.91 green:0.85 blue:0.88 alpha:1.0].CGColor;
    [self.view addSubview:card];

    UILabel *title = [UILabel new];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = @"Runtime Browser (SpringBoard)";
    title.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    title.textColor = [UIColor colorWithRed:0.20 green:0.16 blue:0.18 alpha:1.0];
    [card addSubview:title];

    _rbSwitch = [UISwitch new];
    _rbSwitch.translatesAutoresizingMaskIntoConstraints = NO;
    _rbSwitch.onTintColor = self.green;
    _rbSwitch.on = [NSUserDefaults.standardUserDefaults boolForKey:kRBSwitchKey];
    [_rbSwitch addTarget:self action:@selector(rbSwitchChanged) forControlEvents:UIControlEventValueChanged];
    [card addSubview:_rbSwitch];

    UILabel *desc = [UILabel new];
    desc.translatesAutoresizingMaskIntoConstraints = NO;
    desc.numberOfLines = 0;
    desc.text = @"通过 SpringBoard bridge 读取 Objective-C runtime 元数据（Class / Method / ivar / Property），在局域网浏览器里查看。打开开关后显示访问地址。";
    desc.font = [UIFont systemFontOfSize:12];
    desc.textColor = self.muted;
    [card addSubview:desc];

    _rbStatus = [UILabel new];
    _rbStatus.translatesAutoresizingMaskIntoConstraints = NO;
    _rbStatus.numberOfLines = 0;
    _rbStatus.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightMedium];
    _rbStatus.textColor = self.green;
    [card addSubview:_rbStatus];

    [NSLayoutConstraint activateConstraints:@[
        [heading.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:20],
        [heading.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [card.topAnchor constraintEqualToAnchor:heading.bottomAnchor constant:18],
        [card.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [card.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [title.topAnchor constraintEqualToAnchor:card.topAnchor constant:16],
        [title.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [_rbSwitch.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
        [_rbSwitch.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
        [_rbSwitch.leadingAnchor constraintGreaterThanOrEqualToAnchor:title.trailingAnchor constant:8],
        [desc.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:8],
        [desc.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [desc.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
        [_rbStatus.topAnchor constraintEqualToAnchor:desc.bottomAnchor constant:10],
        [_rbStatus.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [_rbStatus.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
        [_rbStatus.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16],
    ]];
    [self updateRBStatus];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (_rbSwitch.on && !N2IRuntimeServerIsRunning() && g_rl_ready) [self startRB];
    [self updateRBStatus];
}

- (void)rbSwitchChanged {
    if (_rbSwitch.on) {
        if (!g_rl_ready) {
            _rbSwitch.on = NO;
            [self alert:@"请先在 START 页面点 START，等状态变成 ACTIVE 后再打开 Runtime Browser。"];
            return;
        }
        if (![self startRB]) { _rbSwitch.on = NO; return; }
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:kRBSwitchKey];
    } else {
        N2IRuntimeServerStop();
        [NSUserDefaults.standardUserDefaults setBool:NO forKey:kRBSwitchKey];
    }
    [self updateRBStatus];
}

- (BOOL)startRB {
    int r = N2IRuntimeServerStart(8765);
    if (r != 0) { [self alert:[NSString stringWithFormat:@"Runtime Browser 启动失败（端口 8765 被占用，err %d）", r]]; return NO; }
    return YES;
}

- (void)updateRBStatus {
    if (N2IRuntimeServerIsRunning()) {
        NSString *ip = N2IRuntimeServerLocalIP();
        _rbStatus.text = ip.length ? [NSString stringWithFormat:@"已启动 ·  http://%@:%u/", ip, (unsigned)N2IRuntimeServerPort()] : [NSString stringWithFormat:@"已启动 · 端口 %u", (unsigned)N2IRuntimeServerPort()];
    } else {
        _rbStatus.text = @"未启动";
    }
}

- (void)alert:(NSString *)msg {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Runtime Browser" message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}
@end
