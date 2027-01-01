#import "NotifyAboutViewController.h"
#import "NotifyLocalization.h"

@interface NotifyAboutViewController ()
@end

@implementation NotifyAboutViewController

- (UIColor *)green { return [UIColor colorWithRed:0.78 green:0.43 blue:0.55 alpha:1.0]; }
- (UIColor *)muted { return [UIColor colorWithRed:0.51 green:0.43 blue:0.46 alpha:1.0]; }
- (UIColor *)surface { return [UIColor colorWithRed:1.00 green:0.99 blue:0.99 alpha:1.0]; }
- (UIColor *)background { return [UIColor colorWithRed:0.985 green:0.963 blue:0.970 alpha:1.0]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    self.view.backgroundColor = self.background;
    [self buildUI];
}

- (UILabel *)label:(NSString *)text font:(UIFont *)font color:(UIColor *)color {
    UILabel *label = [UILabel new];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.text = text;
    label.font = font;
    label.textColor = color;
    label.numberOfLines = 0;
    return label;
}

- (UIButton *)repositoryRow:(NSString *)name detail:(NSString *)detail URL:(NSString *)URL accessibility:(NSString *)accessibility {
    UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.backgroundColor = self.surface;
    row.layer.cornerRadius = 13;
    row.layer.cornerCurve = kCACornerCurveContinuous;
    row.layer.borderWidth = 1.0 / MAX(self.traitCollection.displayScale, 1.0);
    row.layer.borderColor = [UIColor colorWithRed:0.91 green:0.85 blue:0.88 alpha:1.0].CGColor;
    row.accessibilityLabel = accessibility;
    row.accessibilityHint = NTLocalized(@"about.openInGitHub");

    UIImage *githubMark = [[UIImage imageNamed:@"GitHubMark"] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    UIImageView *icon = [[UIImageView alloc] initWithImage:githubMark];
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    icon.tintColor = self.green;
    icon.contentMode = UIViewContentModeScaleAspectFit;
    UIView *iconWell = [UIView new];
    iconWell.translatesAutoresizingMaskIntoConstraints = NO;
    iconWell.backgroundColor = [UIColor colorWithRed:0.99 green:0.94 blue:0.96 alpha:1.0];
    iconWell.layer.cornerRadius = 19;
    [row addSubview:iconWell];
    [iconWell addSubview:icon];

    UILabel *title = [self label:name font:[UIFont systemFontOfSize:15 weight:UIFontWeightSemibold] color:[UIColor colorWithRed:0.20 green:0.16 blue:0.18 alpha:1.0]];
    [row addSubview:title];
    UILabel *subtitle = [self label:detail font:[UIFont systemFontOfSize:12 weight:UIFontWeightRegular] color:self.muted];
    [row addSubview:subtitle];
    UIImageView *chevron = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"arrow.up.right"]];
    chevron.translatesAutoresizingMaskIntoConstraints = NO;
    chevron.tintColor = self.muted;
    [row addSubview:chevron];

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:70],
        [iconWell.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:13],
        [iconWell.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [iconWell.widthAnchor constraintEqualToConstant:38],
        [iconWell.heightAnchor constraintEqualToConstant:38],
        [icon.centerXAnchor constraintEqualToAnchor:iconWell.centerXAnchor],
        [icon.centerYAnchor constraintEqualToAnchor:iconWell.centerYAnchor],
        [icon.widthAnchor constraintEqualToConstant:19],
        [icon.heightAnchor constraintEqualToConstant:19],
        [title.leadingAnchor constraintEqualToAnchor:iconWell.trailingAnchor constant:12],
        [title.topAnchor constraintEqualToAnchor:row.topAnchor constant:13],
        [title.trailingAnchor constraintLessThanOrEqualToAnchor:chevron.leadingAnchor constant:-8],
        [subtitle.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [subtitle.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:4],
        [subtitle.trailingAnchor constraintLessThanOrEqualToAnchor:chevron.leadingAnchor constant:-8],
        [subtitle.bottomAnchor constraintLessThanOrEqualToAnchor:row.bottomAnchor constant:-12],
        [chevron.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-14],
        [chevron.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [chevron.widthAnchor constraintEqualToConstant:13],
        [chevron.heightAnchor constraintEqualToConstant:13],
    ]];
    [row addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        NSURL *destination = [NSURL URLWithString:URL];
        if (destination) [UIApplication.sharedApplication openURL:destination options:@{} completionHandler:nil];
    }] forControlEvents:UIControlEventTouchUpInside];
    return row;
}

- (void)projectTapped {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NTLocalized(@"about.openProject")
                                                                   message:NTLocalized(@"about.repositoryPending")
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NTLocalized(@"common.ok") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)buildUI {
    UILabel *heading = [self label:NTLocalized(@"tab.about") font:[UIFont systemFontOfSize:28 weight:UIFontWeightSemibold] color:[UIColor colorWithRed:0.20 green:0.16 blue:0.18 alpha:1.0]];

    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    [self.view addSubview:scroll];
    UIStackView *content = [UIStackView new];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = 12;
    [scroll addSubview:content];

    UIView *profile = [UIView new];
    profile.translatesAutoresizingMaskIntoConstraints = NO;
    profile.backgroundColor = self.surface;
    profile.layer.cornerRadius = 18;
    profile.layer.cornerCurve = kCACornerCurveContinuous;
    profile.layer.borderWidth = 1.0 / MAX(self.traitCollection.displayScale, 1.0);
    profile.layer.borderColor = [UIColor colorWithRed:0.91 green:0.85 blue:0.88 alpha:1.0].CGColor;
    [content addArrangedSubview:profile];

    UIImageView *avatar = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"ProfileAvatar"]];
    avatar.translatesAutoresizingMaskIntoConstraints = NO;
    avatar.contentMode = UIViewContentModeScaleAspectFill;
    avatar.clipsToBounds = YES;
    avatar.layer.cornerRadius = 36;
    avatar.layer.cornerCurve = kCACornerCurveCircular;
    avatar.layer.borderWidth = 2;
    avatar.layer.borderColor = [self.green colorWithAlphaComponent:0.7].CGColor;
    [profile addSubview:avatar];

    UILabel *name = [self label:@"SHTM" font:[UIFont monospacedSystemFontOfSize:23 weight:UIFontWeightBold] color:[UIColor colorWithRed:0.20 green:0.16 blue:0.18 alpha:1.0]];
    [profile addSubview:name];
    UILabel *role = [self label:@"NotifyToIsland" font:[UIFont systemFontOfSize:13 weight:UIFontWeightRegular] color:self.muted];
    [profile addSubview:role];

    UIButton *projectButton = [UIButton buttonWithType:UIButtonTypeSystem];
    projectButton.translatesAutoresizingMaskIntoConstraints = NO;
    projectButton.backgroundColor = [UIColor colorWithRed:0.99 green:0.93 blue:0.95 alpha:1.0];
    projectButton.layer.cornerRadius = 10;
    projectButton.layer.cornerCurve = kCACornerCurveContinuous;
    projectButton.layer.borderWidth = 1;
    projectButton.layer.borderColor = [self.green colorWithAlphaComponent:0.25].CGColor;
    projectButton.accessibilityLabel = NTLocalized(@"about.openProject");
    projectButton.accessibilityHint = NTLocalized(@"about.projectStatusHint");
    UIImageView *projectIcon = [[UIImageView alloc] initWithImage:[[UIImage imageNamed:@"GitHubMark"] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    projectIcon.translatesAutoresizingMaskIntoConstraints = NO;
    projectIcon.tintColor = self.green;
    projectIcon.contentMode = UIViewContentModeScaleAspectFit;
    [projectButton addSubview:projectIcon];
    UILabel *projectTitle = [self label:NTLocalized(@"about.openProject") font:[UIFont systemFontOfSize:12 weight:UIFontWeightSemibold] color:self.green];
    [projectButton addSubview:projectTitle];
    UIImageView *projectChevron = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"arrow.up.right"]];
    projectChevron.translatesAutoresizingMaskIntoConstraints = NO;
    projectChevron.tintColor = [self.green colorWithAlphaComponent:0.85];
    [projectButton addSubview:projectChevron];
    [projectButton addTarget:self action:@selector(projectTapped) forControlEvents:UIControlEventTouchUpInside];
    [profile addSubview:projectButton];

    [NSLayoutConstraint activateConstraints:@[
        [profile.heightAnchor constraintEqualToConstant:150],
        [avatar.leadingAnchor constraintEqualToAnchor:profile.leadingAnchor constant:16],
        [avatar.topAnchor constraintEqualToAnchor:profile.topAnchor constant:16],
        [avatar.widthAnchor constraintEqualToConstant:72],
        [avatar.heightAnchor constraintEqualToConstant:72],
        [name.leadingAnchor constraintEqualToAnchor:avatar.trailingAnchor constant:14],
        [name.trailingAnchor constraintLessThanOrEqualToAnchor:profile.trailingAnchor constant:-12],
        [name.topAnchor constraintEqualToAnchor:profile.topAnchor constant:20],
        [role.leadingAnchor constraintEqualToAnchor:name.leadingAnchor],
        [role.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:5],
        [projectButton.leadingAnchor constraintEqualToAnchor:avatar.leadingAnchor],
        [projectButton.trailingAnchor constraintEqualToAnchor:profile.trailingAnchor constant:-16],
        [projectButton.bottomAnchor constraintEqualToAnchor:profile.bottomAnchor constant:-14],
        [projectButton.heightAnchor constraintEqualToConstant:38],
        [projectIcon.leadingAnchor constraintEqualToAnchor:projectButton.leadingAnchor constant:13],
        [projectIcon.centerYAnchor constraintEqualToAnchor:projectButton.centerYAnchor],
        [projectIcon.widthAnchor constraintEqualToConstant:17],
        [projectIcon.heightAnchor constraintEqualToConstant:17],
        [projectTitle.leadingAnchor constraintEqualToAnchor:projectIcon.trailingAnchor constant:8],
        [projectTitle.centerYAnchor constraintEqualToAnchor:projectButton.centerYAnchor],
        [projectTitle.trailingAnchor constraintLessThanOrEqualToAnchor:projectChevron.leadingAnchor constant:-6],
        [projectChevron.trailingAnchor constraintEqualToAnchor:projectButton.trailingAnchor constant:-13],
        [projectChevron.centerYAnchor constraintEqualToAnchor:projectButton.centerYAnchor],
        [projectChevron.widthAnchor constraintEqualToConstant:12],
        [projectChevron.heightAnchor constraintEqualToConstant:12],
    ]];

    UILabel *thanksHeading = [self label:NTLocalized(@"about.specialThanks") font:[UIFont systemFontOfSize:14 weight:UIFontWeightSemibold] color:[UIColor colorWithRed:0.36 green:0.30 blue:0.33 alpha:1.0]];
    [content addArrangedSubview:thanksHeading];
    [content addArrangedSubview:[self repositoryRow:@"Terminus" detail:NTLocalized(@"about.acknowledgment.terminus.detail") URL:@"https://github.com/Revealer-team/Terminus" accessibility:NTLocalized(@"about.acknowledgment.terminus.accessibility")]];
    [content addArrangedSubview:[self repositoryRow:@"Jinsb" detail:NTLocalized(@"about.acknowledgment.jinsb.detail") URL:@"https://github.com/34306/jinsb" accessibility:NTLocalized(@"about.acknowledgment.jinsb.accessibility")]];

    UIView *flex = [UIView new];
    flex.translatesAutoresizingMaskIntoConstraints = NO;
    [flex.heightAnchor constraintGreaterThanOrEqualToConstant:18].active = YES;
    [content addArrangedSubview:flex];

    UILabel *developer = [self label:@"Developed by SHTM" font:[UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightMedium] color:self.muted];
    developer.textAlignment = NSTextAlignmentCenter;
    [content addArrangedSubview:developer];
    UILabel *copyright = [self label:@"Copyright © 2027 SHTM. All rights reserved." font:[UIFont monospacedSystemFontOfSize:9 weight:UIFontWeightRegular] color:[self.muted colorWithAlphaComponent:0.82]];
    copyright.textAlignment = NSTextAlignmentCenter;
    [content addArrangedSubview:copyright];

    [self.view addSubview:heading];
    [NSLayoutConstraint activateConstraints:@[
        [heading.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:20],
        [heading.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [scroll.topAnchor constraintEqualToAnchor:heading.bottomAnchor constant:18],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-8],
        [content.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [content.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [content.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-4],
        [content.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
    ]];
}

@end
