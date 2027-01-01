#import "NTMessagePill.h"
#import "NTIslandLayout.h"
#import "NotifyLocalization.h"

static const CGFloat NTPillHeight = 46;
static const CGFloat NTIconSide = 24;
static const CGFloat NTScrollSpeed = 30; // pt/s, independent of the text length.
static NSString *const NTScrollKey = @"bodyTravel";

@implementation NTMessagePill {
    UIImageView *_icon;
    UILabel *_title;
    UIView *_viewport;
    UIView *_track;
    UILabel *_body;
    UILabel *_repeat;
    CAGradientLayer *_edges;
    CGFloat _lastWidth;
    const N2IProfile *_profile;
    UILabel *_now;
    UILabel *_appName;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = UIColor.blackColor;
    self.layer.cornerCurve = kCACornerCurveCircular;
    self.clipsToBounds = YES;
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    self.accessibilityIdentifier = @"messagePill";
    _icon = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"IslandMark"]];
    _icon.contentMode = UIViewContentModeScaleAspectFit;
    [self addSubview:_icon];

    _title = [UILabel new];
    _title.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    _title.textColor = UIColor.whiteColor;
    _title.lineBreakMode = NSLineBreakByTruncatingTail;
    [self addSubview:_title];

    _viewport = [UIView new];
    _viewport.userInteractionEnabled = NO;
    _viewport.clipsToBounds = YES;
    [self addSubview:_viewport];
    _track = [UIView new];
    [_viewport addSubview:_track];
    _body = [UILabel new];
    _repeat = [UILabel new];
    for (UILabel *line in @[_body, _repeat]) {
        line.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
        line.textColor = [UIColor colorWithWhite:0.84 alpha:1];
        line.numberOfLines = 1;
        [_track addSubview:line];
    }
    _edges = [CAGradientLayer layer];
    _edges.startPoint = CGPointMake(0, 0.5);
    _edges.endPoint = CGPointMake(1, 0.5);
    id solid = (id)UIColor.blackColor.CGColor;
    id clear = (id)UIColor.clearColor.CGColor;
    _edges.colors = @[clear, solid, solid, clear];
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[UIAccessibilityReduceMotionStatusDidChangeNotification,
                                      UIAccessibilityVoiceOverStatusDidChangeNotification,
                                      UIApplicationDidBecomeActiveNotification]) {
        [center addObserver:self selector:@selector(motionChanged:) name:name object:nil];
    }
    return self;
}

- (CGSize)intrinsicContentSize {
    return _profile ? CGSizeMake(_profile->width, _profile->height) : CGSizeMake(340, NTPillHeight);
}

- (void)configurePreviewForSize:(NSString *)size appearance:(NTIslandAppearance)style {
    if (!_now) {
        _now = [UILabel new];
        _appName = [UILabel new];
        _now.text = NTLocalized(@"settings.preview.now");
        _appName.text = NTLocalized(@"settings.preview.app");
        _now.textAlignment = NSTextAlignmentRight;
        [self addSubview:_now];
        [self addSubview:_appName];
        _icon.clipsToBounds = YES;
        _icon.backgroundColor = [UIColor colorWithRed:1 green:0.97 blue:0.98 alpha:1];
        self.accessibilityLabel = NTLocalized(@"settings.preview.label");
        self.accessibilityHint = NTLocalized(@"settings.preview.hint");
        self.accessibilityValue = NTLocalized(@"settings.preview.body");
    }
    const N2IProfile *profile = NTIslandProfile(size);
    BOOL changedSize = _profile != profile;
    _profile = profile;
    _icon.layer.cornerRadius = NTIslandIconRadius(style, profile->iconSide);
    _now.font = _appName.font = [UIFont systemFontOfSize:profile->headerFontSize];
    _now.textColor = NTIslandColor(UIColor.class, style.colors[NTIslandNow]);
    _appName.textColor = NTIslandColor(UIColor.class, style.colors[NTIslandAppName]);
    _title.hidden = profile == &kMiniProfile;
    _title.font = _body.font = _repeat.font = [UIFont systemFontOfSize:profile->messageFontSize];
    _title.text = NTLocalized(@"settings.preview.title");
    _title.textColor = NTIslandColor(UIColor.class, style.colors[NTIslandTitle]);
    NSMutableAttributedString *line = [[NSMutableAttributedString alloc] initWithString:self.accessibilityValue
        attributes:@{NSForegroundColorAttributeName:NTIslandColor(UIColor.class, style.colors[NTIslandBody])}];
    if (_title.hidden) {
        NSString *prefix = [_title.text stringByAppendingString:NTLocalized(@"settings.preview.separator")];
        [line insertAttributedString:[[NSAttributedString alloc] initWithString:prefix
            attributes:@{NSForegroundColorAttributeName:_title.textColor}] atIndex:0];
    }
    _body.attributedText = _repeat.attributedText = line;
    // The layer speed multiplies the same animation used by the real island.
    _track.layer.speed = style.scrollRate;
    if (changedSize) {
        [self invalidateIntrinsicContentSize];
        [self restartScrolling];
    }
}

- (void)configureWithTitle:(NSString *)title body:(NSString *)body {
    if ([_title.text isEqualToString:title] && [self.accessibilityValue isEqualToString:body]) return;
    self.accessibilityLabel = title;
    self.accessibilityValue = body;
    NSCharacterSet *breaks = NSCharacterSet.newlineCharacterSet;
    _title.text = [[title componentsSeparatedByCharactersInSet:breaks] componentsJoinedByString:@" "];
    _body.text = [[body componentsSeparatedByCharactersInSet:breaks] componentsJoinedByString:@" "];
    _repeat.text = _body.text;
    [self restartScrolling];
}

- (void)motionChanged:(NSNotification *)note { [self restartScrolling]; }

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [self restartScrolling];
}

- (void)setHidden:(BOOL)hidden {
    if (self.hidden == hidden) return;
    [super setHidden:hidden];
    [self restartScrolling];
}

- (void)restartScrolling {
    [_track.layer removeAnimationForKey:NTScrollKey];
    _lastWidth = -1;
    [self setNeedsLayout];
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.74 : 1;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat height = CGRectGetHeight(self.bounds);
    CGFloat center = height / 2;
    self.layer.cornerRadius = center;
    CGFloat total = CGRectGetWidth(self.bounds);
    CGFloat width, lineHeight;
    if (_profile) {
        CGFloat side = _profile->iconSide;
        _icon.frame = CGRectMake(_profile->iconCenterX - side/2, center - side/2, side, side);
        CGFloat gap = MIN(total * 0.30, _profile == &kMiniProfile ? 72 : 100);
        CGFloat labelWidth = MAX(0, total/2 - gap - 12);
        _now.frame = CGRectMake(12, kHeaderInset, labelWidth, _profile->headerHeight);
        _appName.frame = CGRectMake(total/2 + gap, kHeaderInset, labelWidth, _profile->headerHeight);
        lineHeight = ceil(_body.font.lineHeight);
        CGFloat left = 61 + (_title.hidden ? 2 : 4);
        CGFloat y = height - kMessageLift - lineHeight - 1;
        width = MAX(0, total - left - ceil(height * 0.42));
        _title.frame = CGRectMake(61, y - lineHeight, width, lineHeight);
        _viewport.frame = CGRectMake(left, y, width, lineHeight);
    } else {
        _icon.frame = CGRectMake(13, center - NTIconSide / 2, NTIconSide, NTIconSide);
        CGFloat start = CGRectGetMaxX(_icon.frame) + 9;
        width = MAX(0, total - start - 17);
        lineHeight = 16;
        _title.frame = CGRectMake(start, center - (_body.text.length ? 17 : 9), width, 18);
        _viewport.frame = CGRectMake(start - 6, center + 1, width + 6, lineHeight);
    }
    if (_lastWidth == width) return;
    _lastWidth = width;
    [_track.layer removeAnimationForKey:NTScrollKey];
    CGFloat lineWidth = ceil([_body sizeThatFits:CGSizeMake(CGFLOAT_MAX, lineHeight)].width);
    BOOL scroll = self.window && !self.hidden && width > 0 && lineWidth > width &&
                  !UIAccessibilityIsReduceMotionEnabled() && !UIAccessibilityIsVoiceOverRunning();
    _repeat.hidden = !scroll;
    _viewport.layer.mask = nil;
    if (!scroll) {
        _track.frame = _viewport.bounds;
        _body.frame = CGRectMake(_profile ? 0 : 6, 0, width, lineHeight);
        return;
    }
    CGFloat stride = lineWidth + kBodyLoopGap;
    CGFloat inset = _profile ? NTIslandFadeWidth(width) : 6;
    _track.frame = CGRectMake(0, 0, inset + 2 * stride, lineHeight);
    _body.frame = CGRectMake(inset, 0, lineWidth, lineHeight);
    _repeat.frame = CGRectOffset(_body.frame, stride, 0);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _edges.frame = _viewport.bounds;
    CGFloat fade = MIN(0.20, inset / CGRectGetWidth(_viewport.bounds));
    _edges.locations = _profile ? @[@(0.1 * fade), @(fade), @(1 - fade), @(1 - 0.1 * fade)]
                                : @[@0, @(fade), @(1 - 2 * fade), @1];
    _viewport.layer.mask = _edges;
    [CATransaction commit];

    // Two complete copies make the last and first frames identical. Never slice a
    // grapheme or change the label string in flight, even for mixed emoji and CJK.
    if (_profile) {
        CABasicAnimation *motion = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
        motion.fromValue = @0;
        motion.toValue = @(-stride);
        motion.duration = stride / NTIslandBaseSpeed(lineWidth, width, inset, self.accessibilityValue.length);
        motion.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
        motion.repeatCount = HUGE_VALF;
        [_track.layer addAnimation:motion forKey:NTScrollKey];
        return;
    }
    CFTimeInterval hold = 1.05;
    CFTimeInterval duration = hold + stride / NTScrollSpeed;
    CAKeyframeAnimation *travel = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.x"];
    travel.values = @[@0, @0, @(-stride)];
    travel.keyTimes = @[@0, @(hold / duration), @1];
    travel.calculationMode = kCAAnimationLinear;
    travel.duration = duration;
    travel.repeatCount = HUGE_VALF;
    [_track.layer addAnimation:travel forKey:NTScrollKey];
}

@end
