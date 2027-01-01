#import "Prefs.h"
#include <math.h>

// Keep one value snapshot for a notification, including both copies of a scrolling line.
typedef NS_ENUM(NSUInteger, NTIslandTextRole) {
    NTIslandTitle, NTIslandBody, NTIslandNow, NTIslandAppName, NTIslandTextRoleCount
};

static NSString *const NTIslandColorKeys[NTIslandTextRoleCount] = {
    @"titleColor", @"bodyColor", @"nowColor", @"appNameColor"
};
static NSString *const NTIslandRadiusKey = @"iconCornerRadius";
static NSString *const NTIslandSpeedKey = @"bodyScrollSpeed";
static const CGFloat NTIslandRadiusMax = 22;
static const CGFloat NTIslandSpeedMin = 0.5;
static const CGFloat NTIslandSpeedMax = 2.0;

typedef struct {
    unsigned int colors[NTIslandTextRoleCount];
    CGFloat iconRadius;
    CGFloat scrollRate;
} NTIslandAppearance;

static inline NTIslandAppearance NTIslandDefaults(void) {
    return (NTIslandAppearance){ .colors = {0xFFFFFF, 0xAAAAAA, 0xAAAAAA, 0xAAAAAA},
                                 .iconRadius = 8, .scrollRate = 1 };
}

static inline NSString *NTIslandHex(unsigned int rgb) {
    return [NSString stringWithFormat:@"#%06X", rgb & 0xFFFFFF];
}

static inline UIColor *NTIslandColor(Class colorClass, unsigned int rgb) {
    if (rgb == 0xFFFFFF) return (UIColor *)[colorClass whiteColor];
    if (rgb == 0xAAAAAA) return [colorClass lightGrayColor];
    return [colorClass colorWithRed:((rgb >> 16) & 255) / 255.0
                             green:((rgb >> 8) & 255) / 255.0 blue:(rgb & 255) / 255.0 alpha:1];
}

static inline CGFloat NTIslandNumber(NSString *key, CGFloat fallback, CGFloat low, CGFloat high) {
    id saved = prefs_get(@"NotifyToisland", key);
    if (![saved isKindOfClass:NSNumber.class]) return fallback;
    double value = [saved doubleValue];
    return isfinite(value) ? fmin(high, fmax(low, value)) : fallback;
}

static inline NTIslandAppearance NTIslandReadAppearance(void) {
    NTIslandAppearance style = NTIslandDefaults();
    for (NSUInteger i = 0; i < NTIslandTextRoleCount; i++) {
        NSString *hex = prefs_get(@"NotifyToisland", NTIslandColorKeys[i]);
        if (![hex isKindOfClass:NSString.class] || hex.length != 7 || ![hex hasPrefix:@"#"]) continue;
        NSScanner *scanner = [NSScanner scannerWithString:[hex substringFromIndex:1]];
        scanner.charactersToBeSkipped = nil;
        unsigned int rgb;
        if ([scanner scanHexInt:&rgb] && scanner.isAtEnd) style.colors[i] = rgb;
    }
    style.iconRadius = NTIslandNumber(NTIslandRadiusKey, style.iconRadius, 0, NTIslandRadiusMax);
    style.scrollRate = NTIslandNumber(NTIslandSpeedKey, style.scrollRate, NTIslandSpeedMin, NTIslandSpeedMax);
    return style;
}

static inline CGFloat NTIslandIconRadius(NTIslandAppearance style, CGFloat side) {
    return fmin(style.iconRadius, side / 2);
}
