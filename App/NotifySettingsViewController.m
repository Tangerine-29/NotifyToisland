#import "NotifySettingsViewController.h"
#import "NotifyLocalization.h"
#import "NTIslandAppearance.h"
#import "NTIslandLayout.h"
#include <stdbool.h>
#include <math.h>

extern bool preview_notif_to_island(void);

enum { NTColorValueTag = 704, NTColorSwatchTag = 705 };

@interface NotifySettingsViewController () <UIColorPickerViewControllerDelegate>
@property (nonatomic, strong) NSArray<UIButton *> *colorRows;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *pendingColors;
@property (nonatomic) NTIslandTextRole editingRole;
@property (nonatomic, weak) UIColorPickerViewController *colorPicker;
@property (nonatomic, strong) UISlider *radiusSlider;
@property (nonatomic, strong) UISlider *speedSlider;
@property (nonatomic, strong) UILabel *radiusValue;
@property (nonatomic, strong) UILabel *speedValue;
@property (nonatomic, strong) NSArray<UIButton *> *sizeButtons;
@property (nonatomic, strong) UILabel *profileLabel;
@property (nonatomic, copy) NSString *profileText;
@end

@implementation NotifySettingsViewController

- (UIColor *)ink { return [UIColor colorWithRed:0.20 green:0.16 blue:0.18 alpha:1.0]; }
- (UIColor *)accentText { return [UIColor colorWithRed:0.61 green:0.24 blue:0.38 alpha:1.0]; }
- (UIColor *)accent { return [UIColor colorWithRed:0.78 green:0.43 blue:0.55 alpha:1.0]; }
- (UIColor *)muted { return [UIColor colorWithRed:0.46 green:0.38 blue:0.41 alpha:1.0]; }
- (UIColor *)surface { return [UIColor colorWithRed:1.00 green:0.99 blue:0.99 alpha:1.0]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.pendingColors = [NSMutableDictionary dictionary];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    self.view.backgroundColor = [UIColor colorWithRed:0.985 green:0.963 blue:0.970 alpha:1.0];
    [self buildUI];
    [self updateSelection];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self savePendingColors];
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(replayPreview) object:nil];
    [self restoreProfileLabel];
}

- (UILabel *)label:(NSString *)text size:(CGFloat)size weight:(UIFontWeight)weight color:(UIColor *)color {
    UILabel *label = [UILabel new];
    label.text = text;
    label.font = [UIFont monospacedSystemFontOfSize:size weight:weight];
    label.textColor = color;
    label.numberOfLines = 0;
    return label;
}

- (UIButton *)sizeButtonWithIndex:(NSInteger)index title:(NSString *)title code:(NSString *)code {
    const N2IProfile *profile = NTIslandProfile(@[@"mini", @"standard", @"large"][index]);
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.tag = index;
    button.accessibilityLabel = [NSString stringWithFormat:NTLocalized(@"settings.size.accessibility"), title];
    button.accessibilityTraits = UIAccessibilityTraitButton;
    button.backgroundColor = [self surface];
    button.layer.cornerRadius = 12;
    button.layer.cornerCurve = kCACornerCurveContinuous;
    button.layer.borderWidth = 1;
    button.layer.borderColor = [UIColor colorWithRed:0.91 green:0.85 blue:0.88 alpha:1.0].CGColor;
    [button addTarget:self action:@selector(sizeTapped:) forControlEvents:UIControlEventTouchUpInside];

    UIView *capsule = [UIView new];
    capsule.tag = 701;
    capsule.userInteractionEnabled = NO;
    capsule.translatesAutoresizingMaskIntoConstraints = NO;
    capsule.backgroundColor = [UIColor colorWithWhite:0.015 alpha:1.0];
    CGFloat capsuleHeight = MIN(34, profile->height * 0.42);
    capsule.layer.cornerRadius = capsuleHeight / 2;
    capsule.layer.cornerCurve = kCACornerCurveCircular;
    capsule.layer.borderWidth = 1;
    capsule.layer.borderColor = [UIColor colorWithWhite:0.20 alpha:1.0].CGColor;
    [button addSubview:capsule];

    UILabel *name = [self label:title size:14 weight:UIFontWeightSemibold color:self.ink];
    name.translatesAutoresizingMaskIntoConstraints = NO;
    name.textAlignment = NSTextAlignmentCenter;
    [button addSubview:name];

    UILabel *codeLabel = [self label:code size:9 weight:UIFontWeightMedium color:[self muted]];
    codeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    codeLabel.textAlignment = NSTextAlignmentCenter;
    [button addSubview:codeLabel];

    NSLayoutConstraint *preferredWidth = [capsule.widthAnchor constraintEqualToConstant:profile->width * 0.26];
    preferredWidth.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [capsule.topAnchor constraintEqualToAnchor:button.topAnchor constant:13],
        [capsule.centerXAnchor constraintEqualToAnchor:button.centerXAnchor],
        preferredWidth,
        [capsule.widthAnchor constraintLessThanOrEqualToAnchor:button.widthAnchor
                                                    multiplier:0.85 * profile->width / kLargeProfile.width],
        [capsule.heightAnchor constraintEqualToConstant:capsuleHeight],
        [name.topAnchor constraintEqualToAnchor:capsule.bottomAnchor constant:9],
        [name.leadingAnchor constraintEqualToAnchor:button.leadingAnchor constant:4],
        [name.trailingAnchor constraintEqualToAnchor:button.trailingAnchor constant:-4],
        [codeLabel.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:3],
        [codeLabel.leadingAnchor constraintEqualToAnchor:button.leadingAnchor constant:3],
        [codeLabel.trailingAnchor constraintEqualToAnchor:button.trailingAnchor constant:-3],
        [codeLabel.bottomAnchor constraintLessThanOrEqualToAnchor:button.bottomAnchor constant:-9],
    ]];
    return button;
}

- (UILabel *)settingLabel:(NSString *)text {
    UILabel *label = [self label:text size:16 weight:UIFontWeightRegular color:self.ink];
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    label.adjustsFontForContentSizeCategory = YES;
    return label;
}

- (UIStackView *)group {
    UIStackView *group = [UIStackView new];
    group.axis = UILayoutConstraintAxisVertical;
    group.layer.cornerRadius = 16;
    group.layer.cornerCurve = kCACornerCurveContinuous;
    group.backgroundColor = self.surface;
    group.layoutMarginsRelativeArrangement = YES;
    group.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(2, 16, 2, 16);
    return group;
}

- (void)addDivider:(UIStackView *)group {
    UIView *line = [UIView new];
    line.backgroundColor = [UIColor colorWithRed:0.93 green:0.89 blue:0.91 alpha:1];
    [line.heightAnchor constraintEqualToConstant:0.5].active = YES;
    [group addArrangedSubview:line];
}

- (UIStackView *)colorControls {
    UIStackView *group = [self group];
    NSArray *names = @[NTLocalized(@"settings.color.title"), NTLocalized(@"settings.color.body"),
                       NTLocalized(@"settings.color.now"), NTLocalized(@"settings.color.app")];
    NSMutableArray *rows = [NSMutableArray array];
    for (NSUInteger i = 0; i < NTIslandTextRoleCount; i++) {
        if (i) [self addDivider:group];
        UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
        row.tag = i;
        row.accessibilityLabel = names[i];
        row.accessibilityIdentifier = NTIslandColorKeys[i];
        [row addTarget:self action:@selector(pickColor:) forControlEvents:UIControlEventTouchUpInside];
        UILabel *name = [self settingLabel:names[i]];
        UILabel *hex = [self label:@"" size:14 weight:UIFontWeightMedium color:self.muted];
        hex.tag = NTColorValueTag;
        hex.numberOfLines = 1;
        [hex setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [hex setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        UIView *swatch = [UIView new];
        swatch.tag = NTColorSwatchTag;
        swatch.layer.cornerRadius = 13;
        swatch.layer.borderWidth = 1;
        swatch.layer.borderColor = [self.ink colorWithAlphaComponent:0.18].CGColor;
        UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[name, hex, swatch]];
        stack.userInteractionEnabled = NO;
        stack.alignment = UIStackViewAlignmentCenter;
        stack.spacing = 12;
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        [row addSubview:stack];
        [NSLayoutConstraint activateConstraints:@[
            [swatch.widthAnchor constraintEqualToConstant:26],
            [swatch.heightAnchor constraintEqualToConstant:26],
            [stack.topAnchor constraintEqualToAnchor:row.topAnchor constant:8],
            [stack.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-8],
            [stack.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
            [stack.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
            [row.heightAnchor constraintGreaterThanOrEqualToConstant:49],
        ]];
        [group addArrangedSubview:row];
        [rows addObject:row];
    }
    self.colorRows = rows;
    return group;
}

- (void)addSlider:(UISlider *)slider title:(NSString *)title valueLabel:(UILabel *)value toGroup:(UIStackView *)group {
    slider.accessibilityLabel = title;
    slider.minimumTrackTintColor = self.accent;
    slider.maximumTrackTintColor = [UIColor colorWithRed:0.92 green:0.87 blue:0.89 alpha:1];
    [slider addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
    [slider addTarget:self action:@selector(sliderEnded:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside];
    [slider addTarget:self action:@selector(sliderCancelled:) forControlEvents:UIControlEventTouchCancel];
    UILabel *label = [self settingLabel:title];
    label.isAccessibilityElement = NO;
    value.isAccessibilityElement = NO;
    value.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightSemibold];
    value.textAlignment = NSTextAlignmentRight;
    [value.widthAnchor constraintGreaterThanOrEqualToConstant:48].active = YES;
    [value setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *caption = [[UIStackView alloc] initWithArrangedSubviews:@[label, value]];
    caption.spacing = 8;
    caption.alignment = UIStackViewAlignmentCenter;
    UIStackView *control = [[UIStackView alloc] initWithArrangedSubviews:@[caption, slider]];
    control.axis = UILayoutConstraintAxisVertical;
    control.layoutMarginsRelativeArrangement = YES;
    control.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(12, 0, 3, 0);
    [slider.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [group addArrangedSubview:control];
}

- (UIStackView *)sliderControls {
    UIStackView *group = [self group];
    self.radiusSlider = [UISlider new];
    self.radiusSlider.accessibilityIdentifier = NTIslandRadiusKey;
    self.radiusSlider.maximumValue = NTIslandRadiusMax;
    self.speedSlider = [UISlider new];
    self.speedSlider.accessibilityIdentifier = NTIslandSpeedKey;
    self.speedSlider.minimumValue = NTIslandSpeedMin;
    self.speedSlider.maximumValue = NTIslandSpeedMax;
    self.radiusValue = [UILabel new];
    self.speedValue = [UILabel new];
    self.radiusValue.textColor = self.speedValue.textColor = self.accentText;
    [self addSlider:self.radiusSlider title:NTLocalized(@"settings.radius") valueLabel:self.radiusValue toGroup:group];
    [self addDivider:group];
    [self addSlider:self.speedSlider title:NTLocalized(@"settings.speed") valueLabel:self.speedValue toGroup:group];
    return group;
}

- (void)buildUI {
    UILabel *title = [self settingLabel:NTLocalized(@"settings.title")];
    title.font = [UIFont systemFontOfSize:24 weight:UIFontWeightSemibold];
    title.accessibilityTraits |= UIAccessibilityTraitHeader;
    UIButton *reset = [UIButton buttonWithType:UIButtonTypeSystem];
    [reset setTitle:NTLocalized(@"settings.reset") forState:UIControlStateNormal];
    reset.tintColor = self.accentText;
    [reset setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [reset setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [reset addTarget:self action:@selector(confirmReset) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *heading = [[UIStackView alloc] initWithArrangedSubviews:@[title, reset]];
    heading.spacing = 8;
    heading.alignment = UIStackViewAlignmentCenter;
    heading.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:heading];

    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.delaysContentTouches = NO;
    scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    scroll.showsVerticalScrollIndicator = NO;
    [self.view addSubview:scroll];
    UIStackView *content = [UIStackView new];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = 10;
    [scroll addSubview:content];

    self.sizeButtons = @[
        [self sizeButtonWithIndex:0 title:NTLocalized(@"settings.size.mini") code:@"MINI / 01"],
        [self sizeButtonWithIndex:1 title:NTLocalized(@"settings.size.standard") code:@"STANDARD / 02"],
        [self sizeButtonWithIndex:2 title:NTLocalized(@"settings.size.large") code:@"LARGE / 03"]
    ];
    UIStackView *sizeRow = [[UIStackView alloc] initWithArrangedSubviews:self.sizeButtons];
    sizeRow.distribution = UIStackViewDistributionFillEqually;
    sizeRow.spacing = 9;
    [content addArrangedSubview:sizeRow];
    self.profileLabel = [self label:@"" size:13 weight:UIFontWeightMedium color:self.muted];
    self.profileLabel.textAlignment = NSTextAlignmentCenter;
    self.profileLabel.numberOfLines = 1;
    self.profileLabel.adjustsFontSizeToFitWidth = YES;
    self.profileLabel.minimumScaleFactor = 0.75;
    [content addArrangedSubview:self.profileLabel];
    [content setCustomSpacing:19 afterView:self.profileLabel];

    UILabel *colorsTitle = [self settingLabel:NTLocalized(@"settings.colors")];
    colorsTitle.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    colorsTitle.accessibilityTraits |= UIAccessibilityTraitHeader;
    [content addArrangedSubview:colorsTitle];
    UIStackView *colors = [self colorControls];
    [content addArrangedSubview:colors];
    [content setCustomSpacing:16 afterView:colors];
    [content addArrangedSubview:[self sliderControls]];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    UILayoutGuide *guide = scroll.contentLayoutGuide;
    NSLayoutConstraint *fullWidth = [scroll.widthAnchor constraintEqualToAnchor:safe.widthAnchor];
    fullWidth.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [heading.topAnchor constraintEqualToAnchor:safe.topAnchor constant:6],
        [heading.leadingAnchor constraintEqualToAnchor:scroll.leadingAnchor constant:20],
        [heading.trailingAnchor constraintEqualToAnchor:scroll.trailingAnchor constant:-20],
        [reset.heightAnchor constraintGreaterThanOrEqualToConstant:44],
        [scroll.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [scroll.topAnchor constraintEqualToAnchor:heading.bottomAnchor constant:22],
        [scroll.widthAnchor constraintLessThanOrEqualToConstant:620],
        [scroll.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor],
        fullWidth,
        [scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [content.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-36],
        [content.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:18],
        [content.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-18],
        [content.topAnchor constraintEqualToAnchor:guide.topAnchor constant:3],
        [content.bottomAnchor constraintEqualToAnchor:guide.bottomAnchor constant:-20],
        [sizeRow.heightAnchor constraintGreaterThanOrEqualToConstant:100],
    ]];
}

- (NSString *)selectedSize {
    NSString *value = prefs_get(@"NotifyToisland", @"islandSize");
    return [@[@"mini", @"standard", @"large"] containsObject:value] ? value : @"standard";
}

- (void)updateSelection {
    NSString *selected = [self selectedSize];
    NSArray<NSString *> *values = @[@"mini", @"standard", @"large"];
    NSUInteger index = [values indexOfObject:selected];
    if (index == NSNotFound) index = 1;
    for (NSUInteger i = 0; i < self.sizeButtons.count; i++) {
        UIButton *button = self.sizeButtons[i];
        BOOL chosen = i == index;
        button.layer.borderColor = chosen ? self.accent.CGColor : [UIColor colorWithRed:0.91 green:0.85 blue:0.88 alpha:1.0].CGColor;
        button.layer.borderWidth = chosen ? 1.5 : 1.0;
        button.backgroundColor = chosen ? [UIColor colorWithRed:0.99 green:0.93 blue:0.95 alpha:1.0] : [self surface];
        button.accessibilityValue = chosen ? NTLocalized(@"settings.selected") : nil;
        button.accessibilityTraits = UIAccessibilityTraitButton | (chosen ? UIAccessibilityTraitSelected : 0);
    }
    const N2IProfile *profile = NTIslandProfile(selected);
    self.profileText = [NSString stringWithFormat:NTLocalized(@"settings.fixed.profile"),
        @[NTLocalized(@"settings.size.mini"), NTLocalized(@"settings.size.standard"), NTLocalized(@"settings.size.large")][index],
        profile->width, profile->height];
    [self restoreProfileLabel];
    [self refreshAppearance];
}

- (void)sizeTapped:(UIButton *)sender {
    NSArray<NSString *> *values = @[@"mini", @"standard", @"large"];
    if (sender.tag < 0 || sender.tag >= (NSInteger)values.count) return;
    [self savePendingColors];
    prefs_set(@"NotifyToisland", @"islandSize", values[(NSUInteger)sender.tag]);
    [self updateSelection];
    [self replayPreview];
}

- (void)updateColorRow:(UIButton *)row rgb:(unsigned int)rgb {
    UILabel *hex = (UILabel *)[row viewWithTag:NTColorValueTag];
    hex.text = NTIslandHex(rgb);
    row.accessibilityValue = hex.text;
    [row viewWithTag:NTColorSwatchTag].backgroundColor = NTIslandColor(UIColor.class, rgb);
}

- (void)refreshAppearance {
    NTIslandAppearance style = NTIslandReadAppearance();
    for (UIButton *row in self.colorRows) [self updateColorRow:row rgb:style.colors[row.tag]];
    NSString *size = self.selectedSize;
    const N2IProfile *profile = NTIslandProfile(size);
    self.radiusSlider.maximumValue = profile->iconSide / 2;
    self.radiusSlider.value = NTIslandIconRadius(style, profile->iconSide);
    self.speedSlider.value = style.scrollRate;
    [self updateSlider:self.radiusSlider commit:NO];
    [self updateSlider:self.speedSlider commit:NO];
}

- (void)pickColor:(UIButton *)sender {
    self.editingRole = (NTIslandTextRole)sender.tag;
    UIColorPickerViewController *picker = self.colorPicker ?: [UIColorPickerViewController new];
    picker.title = sender.accessibilityLabel;
    picker.supportsAlpha = NO;
    picker.selectedColor = [sender viewWithTag:NTColorSwatchTag].backgroundColor;
    if (picker.presentingViewController) return;
    self.colorPicker = picker;
    picker.delegate = self;
    picker.sheetPresentationController.detents = @[UISheetPresentationControllerDetent.mediumDetent,
                                                   UISheetPresentationControllerDetent.largeDetent];
    // Keep the settings page visible while the picker is partially expanded.
    picker.sheetPresentationController.largestUndimmedDetentIdentifier = UISheetPresentationControllerDetentIdentifierMedium;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)colorPickerViewController:(UIColorPickerViewController *)picker
                   didSelectColor:(UIColor *)color continuously:(BOOL)continuously {
    CGFloat r, g, b;
    if (![color getRed:&r green:&g blue:&b alpha:NULL]) return;
    unsigned int rgb = (unsigned int)lround(fmin(1, fmax(0, r)) * 255) << 16 |
                       (unsigned int)lround(fmin(1, fmax(0, g)) * 255) << 8 |
                       (unsigned int)lround(fmin(1, fmax(0, b)) * 255);
    NSString *hex = NTIslandHex(rgb);
    UIButton *row = self.colorRows[self.editingRole];
    if (![row.accessibilityValue isEqualToString:hex]) {
        self.pendingColors[NTIslandColorKeys[self.editingRole]] = hex;
        [self updateColorRow:row rgb:rgb];
        [self schedulePreview];
    }
    // 松手时回调的颜色可能和连续拖动的最后一帧相同。
    if (!continuously) [self savePendingColors];
}

- (void)savePendingColors {
    for (NSString *key in self.pendingColors) {
        prefs_set(@"NotifyToisland", key, self.pendingColors[key]);
    }
    [self.pendingColors removeAllObjects];
}

- (void)updateSlider:(UISlider *)slider commit:(BOOL)commit {
    BOOL radius = slider == self.radiusSlider;
    CGFloat value = radius ? round(slider.value) : round(slider.value * 10) / 10;
    UILabel *label = radius ? self.radiusValue : self.speedValue;
    NSString *text = [NSString stringWithFormat:radius ? @"%.0f pt" : @"%.1f×", value];
    if (![label.text isEqualToString:text]) {
        label.text = text;
        slider.accessibilityValue = text;
    }
    // 拖动时让 UISlider 跟手移动，只在松手后对齐到实际保存的步长。
    if (!commit) return;
    if (slider.value != (float)value) slider.value = (float)value;
    NSString *key = radius ? NTIslandRadiusKey : NTIslandSpeedKey;
    CGFloat fallback = radius ? NTIslandDefaults().iconRadius : NTIslandDefaults().scrollRate;
    if (NTIslandNumber(key, fallback, slider.minimumValue, slider.maximumValue) == value) return;
    prefs_set(@"NotifyToisland", key, @(value));
    [self schedulePreview];
}

- (void)sliderChanged:(UISlider *)slider {
    // VoiceOver 和键盘调节没有 touch-up 事件。
    [self updateSlider:slider commit:!slider.isTracking];
}

- (void)sliderEnded:(UISlider *)slider {
    [self updateSlider:slider commit:YES];
}

- (void)sliderCancelled:(UISlider *)slider {
    NTIslandAppearance style = NTIslandReadAppearance();
    slider.value = slider == self.radiusSlider ? MIN(style.iconRadius, slider.maximumValue) : style.scrollRate;
    [self updateSlider:slider commit:NO];
}

- (void)schedulePreview {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(replayPreview) object:nil];
    [self performSelector:@selector(replayPreview) withObject:nil afterDelay:0.2];
}

- (void)restoreProfileLabel {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(restoreProfileLabel) object:nil];
    self.profileLabel.text = self.profileText;
}

- (void)replayPreview {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(replayPreview) object:nil];
    [self savePendingColors];
    if (self.radiusSlider.isTracking || self.speedSlider.isTracking) {
        [self schedulePreview];
        return;
    }
    [self restoreProfileLabel];
    if (!preview_notif_to_island()) {
        self.profileLabel.text = NTLocalized(@"settings.preview.unavailable");
        [self performSelector:@selector(restoreProfileLabel) withObject:nil afterDelay:2.5];
    }
}

- (void)confirmReset {
    if (self.colorPicker.presentingViewController) {
        [self.colorPicker dismissViewControllerAnimated:YES completion:^{ [self confirmReset]; }];
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NTLocalized(@"settings.reset.title")
        message:NTLocalized(@"settings.reset.detail") preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NTLocalized(@"settings.cancel") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:NTLocalized(@"settings.reset") style:UIAlertActionStyleDestructive
        handler:^(__unused UIAlertAction *action) { [weakSelf resetAppearance]; }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)resetAppearance {
    [self.pendingColors removeAllObjects];
    for (NSUInteger i = 0; i < NTIslandTextRoleCount; i++) prefs_set(@"NotifyToisland", NTIslandColorKeys[i], nil);
    prefs_set(@"NotifyToisland", NTIslandRadiusKey, nil);
    prefs_set(@"NotifyToisland", NTIslandSpeedKey, nil);
    [self refreshAppearance];
    [self replayPreview];
}

@end
