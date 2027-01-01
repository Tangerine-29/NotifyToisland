#import "NotifyTabBarController.h"
#import "NotifyLocalization.h"
#import "NotifyHomeViewController.h"
#import "NotifySettingsViewController.h"
#import "NotifyAboutViewController.h"
#import "NotifyOtherViewController.h"

@implementation NotifyTabBarController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    self.view.backgroundColor = [UIColor colorWithRed:0.985 green:0.963 blue:0.970 alpha:1.0];

    NotifyHomeViewController *terminal = [NotifyHomeViewController new];
    terminal.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"START" image:[UIImage systemImageNamed:@"play.rectangle"] tag:0];
    NotifySettingsViewController *settings = [NotifySettingsViewController new];
    settings.tabBarItem = [[UITabBarItem alloc] initWithTitle:NTLocalized(@"tab.settings") image:[UIImage systemImageNamed:@"slider.horizontal.3"] tag:1];
    NotifyAboutViewController *about = [NotifyAboutViewController new];
    about.tabBarItem = [[UITabBarItem alloc] initWithTitle:NTLocalized(@"tab.about") image:[UIImage systemImageNamed:@"person.crop.circle"] tag:2];
    NotifyOtherViewController *other = [NotifyOtherViewController new];
    other.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"其它" image:[UIImage systemImageNamed:@"ellipsis.circle"] tag:3];
    self.viewControllers = @[terminal, settings, about, other];

    UITabBarAppearance *appearance = [UITabBarAppearance new];
    [appearance configureWithOpaqueBackground];
    appearance.backgroundColor = [UIColor colorWithRed:1.00 green:0.99 blue:0.99 alpha:1.0];
    appearance.shadowColor = [UIColor colorWithRed:0.91 green:0.85 blue:0.88 alpha:1.0];
    appearance.stackedLayoutAppearance.normal.iconColor = [UIColor colorWithRed:0.60 green:0.53 blue:0.56 alpha:1.0];
    appearance.stackedLayoutAppearance.normal.titleTextAttributes = @{
        NSForegroundColorAttributeName: [UIColor colorWithRed:0.60 green:0.53 blue:0.56 alpha:1.0],
        NSFontAttributeName: [UIFont systemFontOfSize:10 weight:UIFontWeightMedium],
    };
    appearance.stackedLayoutAppearance.selected.iconColor = [UIColor colorWithRed:0.78 green:0.43 blue:0.55 alpha:1.0];
    appearance.stackedLayoutAppearance.selected.titleTextAttributes = @{
        NSForegroundColorAttributeName: [UIColor colorWithRed:0.78 green:0.43 blue:0.55 alpha:1.0],
        NSFontAttributeName: [UIFont systemFontOfSize:10 weight:UIFontWeightSemibold],
    };
    self.tabBar.standardAppearance = appearance;
    self.tabBar.scrollEdgeAppearance = appearance;
    self.tabBar.tintColor = [UIColor colorWithRed:0.78 green:0.43 blue:0.55 alpha:1.0];
    self.tabBar.unselectedItemTintColor = [UIColor colorWithRed:0.60 green:0.53 blue:0.56 alpha:1.0];
}
@end
