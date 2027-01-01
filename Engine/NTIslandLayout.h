#import <UIKit/UIKit.h>
#include <math.h>

// Geometry and motion shared by the settings preview and the notification.
static const double kDisplaySeconds = 6.0;
static const double kMaxDisplaySeconds = 15.0;
static const double kBodyScrollSpeed = 48.0; // pt/s
static const CGFloat kBodyLoopGap = 32.0;

// 从创建内容到后续测量，同一条通知始终使用同一份尺寸，避免切换预览时混用两档参数。
typedef struct {
    const char *name;
    double width, height, edge;
    double iconSide, iconCenterX;
    double messageInset, messageFontSize;
    double headerHeight, headerFontSize, headerShift;
} N2IProfile;

// 文字区的预留宽度独立于图标尺寸，放大迷你款图标时保留原有的单行排版。
static const N2IProfile kMiniProfile = {
    .name = "mini", .width = 256, .height = 62, .edge = 8,
    .iconSide = 32, .iconCenterX = 31.5,
    .messageInset = 30, .messageFontSize = 11,
    .headerHeight = 14, .headerFontSize = 8, .headerShift = 19,
};
static const N2IProfile kStandardProfile = {
    .name = "standard", .width = 331, .height = 74, .edge = 11,
    .iconSide = 38, .iconCenterX = 35.5,
    .messageInset = 46, .messageFontSize = 12,
    .headerHeight = 16, .headerFontSize = 9, .headerShift = 27,
};
static const N2IProfile kLargeProfile = {
    .name = "large", .width = 393, .height = 84, .edge = 14,
    .iconSide = 44, .iconCenterX = 38,
    .messageInset = 52, .messageFontSize = 16,
    .headerHeight = 18, .headerFontSize = 12, .headerShift = 53,
};
static const double kHeaderInset = 4.0;
static const double kScreenSideInset = 20.0;
static const double kRowSpacing = 4.0;
static const double kMessageLift = 6.0;

static inline const N2IProfile *NTIslandProfile(NSString *size) {
    if ([size isEqualToString:@"mini"]) return &kMiniProfile;
    if ([size isEqualToString:@"large"]) return &kLargeProfile;
    return &kStandardProfile;
}

static inline double NTIslandDisplaySeconds(NSUInteger length) {
    return fmin(kMaxDisplaySeconds, fmax(kDisplaySeconds, ceil(length / 10.0) + 1.0));
}

static inline CGFloat NTIslandFadeWidth(CGFloat width) {
    return fmin(kBodyLoopGap, width * 0.16);
}

static inline CGFloat NTIslandBaseSpeed(CGFloat lineWidth, CGFloat width, CGFloat fade, NSUInteger length) {
    CGFloat distance = lineWidth - width + 2 * fade;
    return fmax(kBodyScrollSpeed, distance / (NTIslandDisplaySeconds(length) - 1.5));
}
