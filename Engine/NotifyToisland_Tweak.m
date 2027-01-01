// notif_to_island_pure_c.c
// ============================================================================
// 纯 C + objc_msgSend 实现：隐藏原生通知横幅并高优先级弹出到灵动岛。
// 点击路由只在当前 iOS SpringBoard 提供匹配方法签名时安装一个 MSHookMessageEx 回调，
// 将岛元素的点击转交给原始通知 defaultAction。其它交互仍走 SpringBoard 原实现。
//
// 已实测验证版本：
//   - iPhone 14 Pro / iOS 16.0.3（Frida 运行时真机实测）
//   - iPhone Air (iPhone18,4) / iOS 27.0.1 (Build 24A446)（Xcode DeviceSupport arm64e 符号全量核对）
//
// ----------------------------------------------------------------------------
// 【iOS 16.0.3 -> iOS 27.0.1 (24A446) 向上兼容适配总览】
//   [变动 1] SpringBoard 获取灵动岛入口：
//       - iOS 16.0.3: -[SpringBoard systemApertureControllerForMainDisplay]
//       - iOS 27.0.1: 上述方法已删除！改为多屏架构：
//           * 注册入口：-[SpringBoard systemApertureCoordinator] (SBSystemApertureCoordinator，直接实现 -registerElement:)
//           * 场景控制器：-[SBWindowScene systemApertureController]（16/27 均存在；27 可能返回代理类
//             SBSystemApertureControllerProxy，需调用其 -controller 解包底层 SBSystemApertureController，
//             再取 ivar _systemApertureViewController -> _systemApertureManager）
//   [变动 2] 元素标识类：
//       - iOS 16.0.3: _SBSystemApertureElementIdentification
//       - iOS 27.0.1: 已重命名为 SBSAElementIdentification（initWithClientIdentifier:elementIdentifier: 不变）
//   [变动 3] 活动元素主动弹出 Alert：
//       - iOS 16.0.3: -[SAUILayoutSpecifyingElementViewController alertWithReason:]
//       - iOS 27.0.1: 上述方法已删除！改为 -alertWithReason:implicitlyDismissable:（新增 BOOL 参数）；
//                     同时 -systemManagedAlertingActivityAssertionWithReason: 在 16 与 27 均保留可作兜底。
//   [变动 4] 图标 ContentProvider 继承链调整（方法名兼容）：
//       - iOS 16.0.3: SBUISystemApertureImageContentProvider 直接实现 -providedView 与 -setContentColor:
//       - iOS 27.0.1: 重构为继承 SBUISystemApertureAspectFittingContentProvider : SBUISystemApertureCustomContentProvider，
//                     -providedView / -setContentColor: 改由父类提供（实例方法调用仍完全兼容）。
//   [变动 5] 优先级提权与排序（27.0.1 增强）：
//       - iOS 16.0.3: 依赖 Well-Known 顶级 elementIdentifier (systemApertureElementIdentifierLock) + Alerting 态
//       - iOS 27.0.1: SBUISystemApertureElementIdentifierLock 仍保留（内部排序符号更名为
//                     _SBSystemApertureWellKnownActivityElementIdentifiersForComparison），
//                     且 SBSystemApertureProvidedContentElement 新增 -setUrgent: / -setProminent: / -pop，
//                     对应代理回调 systemApertureApertureElementAuthority:isElementUrgentlyVisible:。
//   [不变] 零 Hook 通知拦截整条链路（16 与 27 100% 一致，避开了 BannerDestination / BNPenderQueue 改名坑）：
//       - SBNCNotificationDispatcher (-dispatcher, -bannerDestination)
//       - NCNotificationDispatcher (-alertQueue)
//       - NCNotificationAlertQueue (-queue, -destinationsRegistry)
//       - NCNotificationDestinationsRegistry (-setDestination:ready:)
//       - NCNotificationCollapsingQueue (-peekNextNotificationRequest, -removeNotificationRequest:)
//       - NCNotificationRequest / NCNotificationContent / NCNotificationAlertOptions
//       - （注：若改走旧的 BNPenderQueue 方案，27.0.1 中 -setPenderSuspended:forRequesterWithIdentifier:reason:
//         已更名为 -setSuspended:forRequesterWithIdentifier:reason:，SBNotificationBannerDestination
//         -presentedPresentableVC 已更名为 -presentedPresentable；本代码采用 AlertQueue 方案完全不受影响）
//
// 编译命令示例：
//   xcrun --sdk iphoneos clang -x c -arch arm64 -shared -fPIC \
//     -framework Foundation -framework UIKit -lobjc \
//     notif_to_island_pure_c.c -o NotifToIsland.dylib
// ============================================================================

#import "RLTweak.h"
#import <AudioToolbox/AudioToolbox.h>
static void _n2i_sound_dispose_cb(SystemSoundID sid, void *data) { (void)data; AudioServicesDisposeSystemSoundID(sid); }
#import "Bridge.h"
#import "NTIslandAppearance.h"
#import "NTIslandLayout.h"
#include <stdbool.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <objc/objc.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <dispatch/dispatch.h>

extern void *objc_autoreleasePoolPush(void);
extern void  objc_autoreleasePoolPop(void *pool);
extern id    objc_retain(id obj);
extern void  objc_release(id obj);

// ARM64 / ARM64e 严格匹配的 objc_msgSend 函数指针类型（禁止不强转直接调用可变参 objc_msgSend）
typedef id          (*msg_id_0_t)(id, SEL);
typedef id          (*msg_id_1_t)(id, SEL, id);
typedef id          (*msg_id_2_t)(id, SEL, id, id);
typedef id          (*msg_id_obj_bool_t)(id, SEL, id, bool);
typedef id          (*msg_id_cstr_t)(id, SEL, const char *);
typedef id          (*msg_id_pi_t)(id, SEL, id, int64_t);
typedef const char *(*msg_cstr_0_t)(id, SEL);
typedef NSUInteger  (*msg_uint_0_t)(id, SEL);
typedef unichar     (*msg_char_idx_t)(id, SEL, NSUInteger);
typedef bool        (*msg_bool_0_t)(id, SEL);
typedef bool        (*msg_bool_sel_t)(id, SEL, SEL);
typedef void        (*msg_void_1_t)(id, SEL, id);
typedef void        (*msg_void_2_t)(id, SEL, id, id);
typedef void        (*msg_void_i_t)(id, SEL, int64_t);
typedef void        (*msg_void_d_t)(id, SEL, double);
typedef void        (*msg_void_size_t)(id, SEL, CGSize);
typedef CGRect      (*msg_rect_0_t)(id, SEL);
typedef id          (*msg_id_d_t)(id, SEL, double);
typedef id          (*msg_id_uint_t)(id, SEL, NSUInteger);
typedef id          (*msg_id_pi_id_id_t)(id, SEL, id, int64_t, id, id);
typedef void        (*msg_void_id_id_range_t)(id, SEL, id, id, NSRange);
typedef void        (*msg_void_bool_t)(id, SEL, bool);
typedef void        (*msg_void_obj_bool_t)(id, SEL, id, bool);
typedef void        (*msg_void_obj_obj_obj_bool_obj_obj_t)(id, SEL, id, id, id, bool, id, id);
typedef void        (*msg_perf_delay_t)(id, SEL, SEL, id, double);
typedef void        (*msg_cancel_prev_t)(id, SEL, id, SEL, id);
typedef bool        (*msg_bool_obj_t)(id, SEL, id);
typedef void        (*tap_interaction_orig_t)(id, SEL, id, int64_t, int64_t);

static inline id  C(const char *name) { return (id)objc_getClass(name); }
static inline SEL S(const char *name) { return sel_registerName(name); }
static inline id  NSSTR(const char *utf8) {
    return ((msg_id_cstr_t)objc_msgSend)(C("NSString"), S("stringWithUTF8String:"), utf8 ? utf8 : "");
}
static inline bool responds(id obj, const char *sel_name) {
    if (!obj) return false;
    return ((msg_bool_sel_t)objc_msgSend)(obj, S("respondsToSelector:"), S(sel_name));
}
static inline id get_ivar_obj(id obj, const char *ivar_name) {
    if (!obj) return nil;
    // 沿继承链查找 ivar，避免父类重构后直接查当前类漏掉
    for (Class cls = object_getClass(obj); cls != Nil; cls = class_getSuperclass(cls)) {
        Ivar iv = class_getInstanceVariable(cls, ivar_name);
        if (iv) return object_getIvar(obj, iv);
    }
    return nil;
}
static inline const char *nsstr_utf8(id obj) {
    if (!responds(obj, "UTF8String")) return "";
    const char *s = ((msg_cstr_0_t)objc_msgSend)(obj, S("UTF8String"));
    return s ? s : "";
}

static id source_app_icon(id bundle) {
    id imageClass = C("UIImage");
    if (!bundle || !*nsstr_utf8(bundle) || !responds(imageClass, "_applicationIconImageForBundleIdentifier:format:")) return nil;
    return ((msg_id_pi_t)objc_msgSend)(imageClass,
        S("_applicationIconImageForBundleIdentifier:format:"), bundle, 2);
}

static id source_app_display_name(id bundle) {
    if (!bundle || !*nsstr_utf8(bundle)) return nil;
    id controllerClass = C("SBApplicationController");
    id controller = responds(controllerClass, "sharedInstance")
        ? ((msg_id_0_t)objc_msgSend)(controllerClass, S("sharedInstance")) : nil;
    id application = responds(controller, "applicationWithBundleIdentifier:")
        ? ((msg_id_1_t)objc_msgSend)(controller, S("applicationWithBundleIdentifier:"), bundle) : nil;
    id name = responds(application, "displayName")
        ? ((msg_id_0_t)objc_msgSend)(application, S("displayName")) : nil;
    if (!name || !*nsstr_utf8(name)) {
        name = responds(application, "localizedName")
            ? ((msg_id_0_t)objc_msgSend)(application, S("localizedName")) : nil;
    }
    return name && *nsstr_utf8(name) ? name : nil;
}

static int preferred_island_layout_mode(void) {
    // The system's size-fitting and edge-outset calculations are only used for
    // custom mode (3). Keep every profile there, then supply its own outer size
    // through the element's preferredEdgeOutsets implementation below.
    return 3;
}

typedef struct {
    const N2IProfile *profile;
    NTIslandAppearance appearance;
    CGSize header, icon, body;
    CGPoint headerOffset, iconCenter;
    NSUInteger bodyStart;
    CGFloat messageWidth;
    bool hasAppIcon;
    bool fitStatusText;
} N2IContentLayout;

static N2IContentLayout gActiveLayout = { .profile = &kStandardProfile };

static N2IContentLayout n2i_content_layout(const N2IProfile *profile, double sensorWidth, double screenWidth) {
    const double cutout = sensorWidth > 1.0 ? sensorWidth : 125.3;
    const double innerWidth = profile->width - 2.0 * profile->edge;
    const double rowHeight = profile->height - 2.0 * profile->edge - profile->headerHeight - kRowSpacing;

    // 顶部两侧标签向相机内收，长应用名与传感器之间预留 3 pt。
    const double headerY = kHeaderInset + profile->headerHeight * 0.5;
    const double headerShift = profile->headerShift;
    // 大号在窄屏上会被压缩，按屏幕两侧各留 20 pt 估算顶部可用宽度。
    const double availableWidth = screenWidth > 2.0 * kScreenSideInset
        ? fmin(profile->width, screenWidth - 2.0 * kScreenSideInset) : profile->width;
    const double headerWidth = fmax(0.0, (availableWidth - cutout) * 0.5 - profile->edge - headerShift - 3.0);
    // 三档的文字区都从岛的左边缘向内约 61 pt 开始。下方的正文要避开右侧圆弧。
    const double messageLeft = 61.0;
    const double cornerInset = ceil(profile->height * 0.42);

    return (N2IContentLayout){
        .profile = profile,
        .appearance = NTIslandReadAppearance(),
        .header = CGSizeMake(headerWidth, profile->headerHeight),
        .icon = CGSizeMake(profile->iconSide, profile->iconSide),
        .body = CGSizeMake(fmax(48.0, innerWidth - profile->messageInset),
                           profile == &kMiniProfile ? rowHeight : fmax(profile->iconSide, rowHeight)),
        .headerOffset = CGPointMake(headerShift, headerY - profile->height * 0.5),
        .iconCenter = CGPointMake(profile->iconCenterX, profile->height * 0.5),
        .messageWidth = fmax(0, availableWidth - messageLeft - cornerInset),
    };
}

static const N2IProfile *n2i_selected_profile(void) {
    return NTIslandProfile(rl_pref_string("NotifyToisland", "islandSize"));
}

static id island_limit_text(id text, NSUInteger maxUnits) {
    id value = text ? text : NSSTR("");
    if (!responds(value, "length")) return value;
    NSUInteger length = ((msg_uint_0_t)objc_msgSend)(value, S("length"));
    if (length <= maxUnits || maxUnits < 2) return value;
    NSUInteger cut = maxUnits - 1;
    unichar left = ((msg_char_idx_t)objc_msgSend)(value, S("characterAtIndex:"), cut - 1);
    unichar right = ((msg_char_idx_t)objc_msgSend)(value, S("characterAtIndex:"), cut);
    if (left >= 0xD800 && left <= 0xDBFF && right >= 0xDC00 && right <= 0xDFFF) cut--;
    id prefix = ((msg_id_uint_t)objc_msgSend)(value, S("substringToIndex:"), cut);
    return ((msg_id_1_t)objc_msgSend)(prefix, S("stringByAppendingString:"), NSSTR("…"));
}

static NSString *n2i_single_line(NSString *text) {
    return [[text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]
            componentsJoinedByString:@" "];
}

static NSString *island_compact_line(NSString *title, NSString *body) {
    NSString *line = body.length ? [[title stringByAppendingString:@"："] stringByAppendingString:body] : title;
    return n2i_single_line(line);
}

static id island_join_lines(id first, id second) {
    id a = first ? first : NSSTR("");
    id b = second ? second : NSSTR("");
    id withNewline = ((msg_id_1_t)objc_msgSend)(a, S("stringByAppendingString:"), NSSTR("\n"));
    return ((msg_id_1_t)objc_msgSend)(withNewline, S("stringByAppendingString:"), b);
}

static id island_text_provider(id textClass, id text, id font, id color,
                               int64_t style, int64_t lines, int64_t alignment) {
    id alloced = ((msg_id_0_t)objc_msgSend)(textClass, S("alloc"));
    id provider = nil;
    if (responds(alloced, "initWithText:style:font:textColor:")) {
        provider = ((msg_id_pi_id_id_t)objc_msgSend)(alloced,
            S("initWithText:style:font:textColor:"), text ? text : NSSTR(""), style, font, color);
    } else {
        provider = ((msg_id_pi_t)objc_msgSend)(alloced,
            S("initWithText:style:"), text ? text : NSSTR(""), style);
    }
    if (provider) {
        ((msg_void_1_t)objc_msgSend)(provider, S("setContentColor:"), color);
        if (responds(provider, "setNumberOfLines:"))
            ((msg_void_i_t)objc_msgSend)(provider, S("setNumberOfLines:"), lines);
        if (responds(provider, "setTextAlignment:"))
            ((msg_void_i_t)objc_msgSend)(provider, S("setTextAlignment:"), alignment);
    }
    return provider;
}

static UIView *n2i_content_view(id provider) {
    if (responds(provider, "providedView")) return ((msg_id_0_t)objc_msgSend)(provider, S("providedView"));
    if (responds(provider, "_providedView")) return ((msg_id_0_t)objc_msgSend)(provider, S("_providedView"));
    return nil;
}

// 只修改图标承载视图。容器内可能还有角标，选择面积最大的图片，保留其他子视图。
static UIImageView *n2i_icon_image_view(UIView *view, NSUInteger depth) {
    if ([view isKindOfClass:C("UIImageView")]) return (UIImageView *)view;
    if (depth == 0) return nil;
    NSArray<UIView *> *children = view.subviews;
    UIImageView *best = nil;
    CGFloat bestArea = -1;
    for (NSUInteger i = 0, count = children.count; i < count; i++) {
        UIImageView *image = n2i_icon_image_view([children objectAtIndex:i], depth - 1);
        if (!image || image.hidden) continue;
        CGSize size = image.bounds.size;
        // 首次测量时主图可能还没有 bounds，避免把已经排好版的小角标当成主图。
        if (size.width <= 0 || size.height <= 0) size = image.intrinsicContentSize;
        CGFloat area = fmax(0, size.width) * fmax(0, size.height);
        if (area > bestArea) {
            best = image;
            bestArea = area;
        }
    }
    return best;
}

static const NSInteger kIconBackingTag = 0x4E324943;
static const NSInteger kIconCornersTag = 0x4E32494B;

// 宿主可能在测量结束后把图片视图拉到整行宽。所有图层都按同一正方形等比居中。
static void n2i_fit_icon_overlay(UIImageView *overlay, UIView *host) {
    overlay.contentMode = UIViewContentModeScaleAspectFit;
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.frame = host.bounds;
    overlay.accessibilityElementsHidden = YES;
}

// 系统图标可能已带透明圆角。只在小半径时用同一张图的内侧颜色补底，
// 前景完整显示原图。保留宿主的 image，补底无法创建时仍能显示原图。
static void n2i_update_icon_backing(UIImageView *view, BOOL needed) {
    UIImageView *back = (UIImageView *)[view viewWithTag:kIconBackingTag];
    UIImage *source = needed ? view.image : nil;
    CGSize size = source.size;
    if (!source || source.isSymbolImage || size.width <= 0 || size.width != size.height) {
        [back removeFromSuperview];
        return;
    }
    if (back && [back.image isEqual:source]) return;
    [back removeFromSuperview];
    back = [C("UIImageView") new];
    UIImageView *front = [C("UIImageView") new];
    back.tag = kIconBackingTag;
    n2i_fit_icon_overlay(back, view);
    n2i_fit_icon_overlay(front, back);
    back.image = front.image = source;
    if (!back.image || !front.image) return;
    // 只放大底图。原始图标不透明的部分由完整前景覆盖，角标仍然在最上层。
    back.layer.contentsRect = CGRectMake(0.10, 0.10, 0.80, 0.80);
    [back addSubview:front];
    if (front.superview) [view insertSubview:back atIndex:0];
}

// 宽容器的 cornerRadius 只影响整行的两端。单独绘制四个黑角，与图标等比缩放，
// 中间保持透明，原图始终由系统显示。
static void n2i_update_icon_corners(UIImageView *view, CGFloat side, CGFloat radius) {
    UIImageView *corners = (UIImageView *)[view viewWithTag:kIconCornersTag];
    if (side <= 0 || radius <= 0 || !view.image) {
        [corners removeFromSuperview];
        return;
    }
    if (corners && corners.layer.cornerRadius == radius && corners.image.size.width == side) return;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.opaque = NO;
    format.scale = 3;
    CGRect square = CGRectMake(0, 0, side, side);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:square.size format:format];
    NSData *data = [renderer PNGDataWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef ctx = context.CGContext;
        CGContextAddRect(ctx, square);
        CGPathRef outline = CGPathCreateWithRoundedRect(square, radius, radius, NULL);
        CGContextAddPath(ctx, outline);
        CGPathRelease(outline);
        CGContextSetRGBFillColor(ctx, 0, 0, 0, 1);
        CGContextEOFillPath(ctx);
    }];
    UIImage *image = data ? [C("UIImage") imageWithData:data scale:format.scale] : nil;
    if (!image) return;
    if (!corners) {
        corners = [C("UIImageView") new];
        if (!corners) return;
        corners.tag = kIconCornersTag;
        n2i_fit_icon_overlay(corners, view);
        corners.clipsToBounds = YES;
        [view insertSubview:corners atIndex:[view viewWithTag:kIconBackingTag] ? 1 : 0];
    }
    corners.image = image;
    corners.layer.cornerRadius = radius;
}

// 创建和重新测量时都传入已经解析出的 UIView，避免再次向 UIView 索取 providedView。
static void n2i_apply_icon_radius(UIView *view, const N2IContentLayout *layout) {
    if (!layout->hasAppIcon || !responds(view, "layer")) return;
    UIImageView *image = n2i_icon_image_view(view, 4);
    UIView *target = image ?: view;
    CGFloat radius = NTIslandIconRadius(layout->appearance, layout->icon.width);
    if (image) {
        image.contentMode = UIViewContentModeScaleAspectFit;
        n2i_update_icon_backing(image, radius < layout->icon.width * 0.30);
        n2i_update_icon_corners(image, layout->icon.width, radius);
    }
    // 首次测量时 bounds 可能还是原图尺寸。仅在视图实际缩放时把显示点数换算到图层坐标。
    CGFloat width = target.bounds.size.width;
    CGFloat displayedWidth = target.frame.size.width;
    if (width > 0 && displayedWidth > 0) radius *= width / displayedWidth;
    target.layer.cornerRadius = radius;
    target.clipsToBounds = YES;
}

static double body_display_seconds(id text) {
    NSUInteger length = responds(text, "length") ? ((msg_uint_0_t)objc_msgSend)(text, S("length")) : 0;
    // 保留原有的通知停留时间范围，滚动本身由 Core Animation 驱动。
    return NTIslandDisplaySeconds(length);
}

// 只移动文字轨道。系统再次测量或重新挂载视图时，保留正在播放的动画，补回被清掉的动画。
static bool n2i_start_body_scroll(UIView *track, CGFloat lineWidth, CGFloat visibleWidth,
                                  CGFloat fade, NSString *body, CGFloat rate) {
    NSString *key = NSSTR("n2i.body.scroll");
    if ([track.layer animationForKey:key]) return true;
    CGFloat stride = lineWidth + kBodyLoopGap;
    CGFloat speed = NTIslandBaseSpeed(lineWidth, visibleWidth, fade, body.length);
    CABasicAnimation *travel = [C("CABasicAnimation") animationWithKeyPath:NSSTR("transform.translation.x")];
    if (!travel) return false;
    travel.fromValue = @0;
    travel.toValue = @(-stride);
    travel.timingFunction = [C("CAMediaTimingFunction") functionWithName:kCAMediaTimingFunctionLinear];
    // 在按正文长度计算出的速度上应用倍率，长消息也能响应慢速设置。
    travel.duration = stride / (speed * rate);
    travel.repeatDuration = kMaxDisplaySeconds + travel.duration;
    travel.removedOnCompletion = NO;
    [track.layer addAnimation:travel forKey:key];
    return [track.layer animationForKey:key] != nil;
}

// 两端各用一条预先绘制的黑色渐变，避免整行遮罩或依赖渐变层的颜色数组。
static NSData *n2i_edge_png(bool right) {
    static NSData *edges[2];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const int samples = 128;
        UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
        format.scale = 1;
        format.opaque = NO;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
            initWithSize:CGSizeMake(samples, 1) format:format];
        for (int side = 0; side < 2; side++) {
            edges[side] = [renderer PNGDataWithActions:^(UIGraphicsImageRendererContext *context) {
                for (int x = 0; x < samples; x++) {
                    // 最外侧 10% 完全融入黑底，其余部分平滑过渡到透明。
                    CGFloat t = fmax(0, (x / (samples - 1.0) - 0.1) / 0.9);
                    CGFloat alpha = 1 - t * t * (3 - 2 * t);
                    CGContextSetRGBFillColor(context.CGContext, 0, 0, 0, alpha);
                    CGContextFillRect(context.CGContext, CGRectMake(side ? samples - x - 1 : x, 0, 1, 1));
                }
            }];
        }
    });
    return edges[right];
}

static void n2i_add_body_edges(UIView *viewport, CGFloat fade) {
    if (fade <= 0) return;
    CGSize size = viewport.bounds.size;
    for (int right = 0; right < 2; right++) {
        NSData *data = n2i_edge_png(right);
        if (!data) continue;
        UIImage *image = (UIImage *)[C("UIImage") imageWithData:data];
        if (!image) continue;
        UIImageView *edge = [C("UIImageView") new];
        edge.image = image;
        edge.contentMode = UIViewContentModeScaleToFill;
        edge.frame = CGRectMake(right ? size.width - fade : 0, 0, fade, size.height);
        if (edge) [viewport addSubview:edge];
    }
}

static const NSInteger kBodyRowsTag = 0x4E324952;
static const NSInteger kBodyViewportTag = 0x4E324942;
static const NSInteger kBodyTitleTag = 0x4E324954;

static void n2i_clear_body_rows(UILabel *host) {
    [[host viewWithTag:kBodyRowsTag] removeFromSuperview];
    host.accessibilityLabel = nil;
}

static CGFloat n2i_line_width(UILabel *label) {
    // 测完整单行。保留小数点宽度，避免把不足一整点的溢出算成刚好放下。
    CGFloat width = [label sizeThatFits:CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX)].width;
    return width > 0 && isfinite(width) ? width : label.intrinsicContentSize.width;
}

static void n2i_prepare_scroll_label(UILabel *label) {
    if (!label) return;
    label.numberOfLines = 1;
    label.lineBreakMode = NSLineBreakByClipping;
    label.adjustsFontSizeToFitWidth = NO;
    label.minimumScaleFactor = 1.0;
    label.textAlignment = NSTextAlignmentLeft;
}

static bool n2i_scroll_body(UILabel *host, const N2IContentLayout *layout, NSAttributedString *styled) {
    if (!responds(host, "viewWithTag:") || !responds(host, "setTextColor:")) return false;
    NSUInteger bodyStart = layout->bodyStart;
    NSString *text = responds(host, "text") ? host.text : nil;
    if (!text.length && responds(host, "attributedText")) text = host.attributedText.string;
    bool compact = layout->profile == &kMiniProfile;
    CGFloat width = layout->messageWidth;
    CGFloat measuredWidth = host.bounds.size.width;
    if (measuredWidth > 0) width = fmin(width, measuredWidth);

    UIView *rows = [host viewWithTag:kBodyRowsTag];
    UIView *viewport = [rows viewWithTag:kBodyViewportTag];
    UILabel *title = (UILabel *)[rows viewWithTag:kBodyTitleTag];
    UIView *track = viewport.subviews.firstObject;
    UILabel *first = (UILabel *)track.subviews.firstObject;
    if ((!compact && !bodyStart) || bodyStart >= text.length || width <= 0 ||
        UIAccessibilityIsReduceMotionEnabled() || UIAccessibilityIsVoiceOverRunning()) {
        if (rows) n2i_clear_body_rows(host);
        return false;
    }
    UIFont *font = responds(host, "font") ? host.font : nil;
    if (!font) font = [C("UIFont") systemFontOfSize:layout->profile->messageFontSize];
    if (rows && (![host.accessibilityLabel isEqualToString:text] || (compact ? title != nil : !title) ||
                 !first.text.length || first.font.pointSize != font.pointSize)) {
        n2i_clear_body_rows(host);
        viewport = nil;
        title = first = nil;
    }

    NSString *body = bodyStart ? [text substringFromIndex:bodyStart] : @"";
    if (!viewport) {
        first = [C("UILabel") new];
        first.font = font;
        if (compact) {
            // 小号的标题、冒号和正文共用一条轨道，保留各自的颜色。
            first.attributedText = styled;
        } else {
            title = [C("UILabel") new];
            title.tag = kBodyTitleTag;
            title.font = font;
            title.text = [text substringToIndex:bodyStart - 1];
            title.textColor = NTIslandColor(C("UIColor"), layout->appearance.colors[NTIslandTitle]);
            title.lineBreakMode = NSLineBreakByTruncatingTail;
            title.isAccessibilityElement = NO;
            // 保留正文实际的字体与字距。换行消息仍要先合并成一行。
            NSString *line = n2i_single_line(body);
            if ([line isEqualToString:body] && styled.length == text.length)
                first.attributedText = [styled attributedSubstringFromRange:NSMakeRange(bodyStart, body.length)];
            if (!first.text.length) {
                first.textColor = NTIslandColor(C("UIColor"), layout->appearance.colors[NTIslandBody]);
                first.text = line;
            }
        }
        // 富文本可能带有尾部省略的段落样式，赋值后再设定轨道的显示方式。
        n2i_prepare_scroll_label(first);
    }
    CGFloat titleWidth = compact ? 0 : n2i_line_width(title);
    CGFloat lineWidth = n2i_line_width(first);
    CGFloat height = font.lineHeight;
    if (!(lineWidth > 0 && height > 0 && (compact || titleWidth > 0))) {
        if (viewport) n2i_clear_body_rows(host);
        return false;
    }
    // 岛内固定保留左边距。宿主可能按短文本自身的宽度收紧，此时不再重复扣边距。
    CGFloat left = compact ? 2.0 : 4.0;
    if (lineWidth + left <= layout->messageWidth && lineWidth <= width)
        left = fmin(left, width - lineWidth);
    CGFloat visibleWidth = fmax(1, width - left);
    bool scroll = lineWidth > visibleWidth;
    CGFloat fade = scroll ? NTIslandFadeWidth(visibleWidth) : 0;
    if (viewport) {
        // 同一条通知的几何信息不变时，不重排，也不从头播放。
        if (fabs(CGRectGetWidth(viewport.bounds) - visibleWidth) < 0.5 &&
            track.subviews.count == (scroll ? 2u : 1u)) {
            if (!scroll || n2i_start_body_scroll(track, lineWidth, visibleWidth, fade, body, layout->appearance.scrollRate)) return true;
            n2i_clear_body_rows(host);
            return false;
        }
        n2i_clear_body_rows(host);
        [first removeFromSuperview];
    }
    if (!scroll && (compact || (titleWidth <= width && [body isEqualToString:first.text]))) return false;

    rows = [C("UIView") new];
    viewport = [C("UIView") new];
    track = [C("UIView") new];
    if (!rows || !viewport || !track || !first.text.length) return false;
    viewport.tag = kBodyViewportTag;
    viewport.frame = CGRectMake(left, compact ? 0 : height, visibleWidth, height);
    viewport.clipsToBounds = YES;
    viewport.userInteractionEnabled = NO;
    viewport.accessibilityElementsHidden = YES;
    // 首字起始时位于渐隐区内侧。两份完整正文相隔一个固定空隙，循环接缝处画面相同。
    CGFloat stride = lineWidth + kBodyLoopGap;
    track.frame = CGRectMake(0, 0, fade + lineWidth + (scroll ? stride : 0), height);
    [viewport addSubview:track];
    for (int i = 0; i < (scroll ? 2 : 1); i++) {
        UILabel *copy = i == 0 ? first : [C("UILabel") new];
        if (!copy) return false;
        if (i) {
            copy.font = first.font;
            copy.attributedText = first.attributedText;
            if (!copy.text.length) {
                copy.textColor = first.textColor;
                copy.text = first.text;
            }
            n2i_prepare_scroll_label(copy);
        }
        copy.frame = CGRectMake(fade + i * stride, 0, lineWidth, height);
        [track addSubview:copy];
    }
    if (!track.superview || track.subviews.count != (scroll ? 2u : 1u)) return false;
    if (scroll && !n2i_start_body_scroll(track, lineWidth, visibleWidth, fade, body, layout->appearance.scrollRate)) return false;
    n2i_add_body_edges(viewport, fade);

    // 先在屏外组好整行。宿主始终保留可读原文，滚动视图无法挂载或被移除时自然回退。
    rows.tag = kBodyRowsTag;
    rows.userInteractionEnabled = NO;
    rows.accessibilityElementsHidden = YES;
    rows.clipsToBounds = YES;
    rows.translatesAutoresizingMaskIntoConstraints = NO;
    if (!compact) {
        title.frame = CGRectMake(0, 0, width, height);
        [rows addSubview:title];
        if (!title.superview) return false;
    }
    [rows addSubview:viewport];
    if (!viewport.superview || CGRectIsEmpty(first.bounds)) return false;
    rows.backgroundColor = (UIColor *)[C("UIColor") blackColor];
    [host addSubview:rows];
    if (!rows.superview) return false;
    [rows.leftAnchor constraintEqualToAnchor:host.leftAnchor].active = YES;
    [rows.centerYAnchor constraintEqualToAnchor:host.centerYAnchor].active = YES;
    [rows.widthAnchor constraintEqualToAnchor:host.widthAnchor].active = YES;
    [rows.heightAnchor constraintEqualToConstant:height * (compact ? 1 : 2)].active = YES;
    host.accessibilityLabel = text;
    return true;
}

// 保留系统标签的字体和段落设置，只给实际显示出来的标题和正文分色。
static void n2i_style_message(id view, const N2IContentLayout *layout) {
    NSUInteger bodyStart = layout->bodyStart;
    if (!view) return;
    if (!responds(view, "setAttributedText:") ||
        (!responds(view, "text") && !responds(view, "attributedText"))) {
        // 如果提供的是容器，就给里面的文字标签分色。
        if (!responds(view, "subviews")) return;
        id children = ((msg_id_0_t)objc_msgSend)(view, S("subviews"));
        NSUInteger count = ((msg_uint_0_t)objc_msgSend)(children, S("count"));
        for (NSUInteger i = 0; i < count; i++) {
            id child = ((msg_id_uint_t)objc_msgSend)(children, S("objectAtIndex:"), i);
            n2i_style_message(child, layout);
        }
        return;
    }

    id original = responds(view, "attributedText") ? ((msg_id_0_t)objc_msgSend)(view, S("attributedText")) : nil;
    id text = original;
    if (!text && responds(view, "text")) text = ((msg_id_0_t)objc_msgSend)(view, S("text"));
    NSUInteger length = ((msg_uint_0_t)objc_msgSend)(text, S("length"));
    bool titleOnly = bodyStart == 0;
    if (bodyStart >= length) {
        if (responds(view, "viewWithTag:") && [view viewWithTag:kBodyRowsTag]) n2i_clear_body_rows(view);
        return;
    }

    id styled = original ? ((msg_id_0_t)objc_msgSend)(original, S("mutableCopy"))
        : ((msg_id_1_t)objc_msgSend)(((msg_id_0_t)objc_msgSend)(C("NSMutableAttributedString"), S("alloc")),
                                   S("initWithString:"), text);
    if (!styled) return;
    SEL add = S("addAttribute:value:range:");
    if (!original && responds(view, "font")) {
        id font = ((msg_id_0_t)objc_msgSend)(view, S("font"));
        if (font) ((msg_void_id_id_range_t)objc_msgSend)(styled, add, NSSTR(NSFontAttributeName.UTF8String),
                                                        font, NSMakeRange(0, length));
    }
    id colorKey = NSSTR(NSForegroundColorAttributeName.UTF8String);
    id titleColor = NTIslandColor(C("UIColor"), layout->appearance.colors[NTIslandTitle]);
    id bodyColor = NTIslandColor(C("UIColor"), layout->appearance.colors[NTIslandBody]);
    ((msg_void_id_id_range_t)objc_msgSend)(styled, add, colorKey, titleColor, NSMakeRange(0, titleOnly ? length : bodyStart));
    if (!titleOnly)
        ((msg_void_id_id_range_t)objc_msgSend)(styled, add, colorKey, bodyColor, NSMakeRange(bodyStart, length - bodyStart));
    if (!original || !((msg_bool_obj_t)objc_msgSend)(original, S("isEqualToAttributedString:"), styled))
        ((msg_void_1_t)objc_msgSend)(view, S("setAttributedText:"), styled);
    if (layout->fitStatusText) {
        // 短暂的连接提示要一次读完，按系统最终给出的标签宽度缩放。
        if ([view isKindOfClass:C("UILabel")]) {
            UILabel *label = view;
            if ([label viewWithTag:kBodyRowsTag]) n2i_clear_body_rows(label);
            label.numberOfLines = 1;
            label.textAlignment = NSTextAlignmentCenter;
            label.minimumScaleFactor = 0.7;
            label.adjustsFontSizeToFitWidth = YES;
            label.baselineAdjustment = UIBaselineAdjustmentAlignCenters;
        }
    } else if (layout->messageWidth > 0) {
        n2i_scroll_body(view, layout, styled);
    }
    objc_release(styled);
}

// 宿主会在布局时重新设置 frame。用固定的显示值保持位置，不修改宿主测量的几何信息。
// 起止值相同，不产生移动。每个轴使用固定键，重复测量时不叠加。
static void n2i_pin_axis(id layer, const char *axis, double value, bool relative) {
    id key = strcmp(axis, "position.x") == 0 ? NSSTR("n2i.content.x") : NSSTR("n2i.content.y");
    if (((msg_id_1_t)objc_msgSend)(layer, S("animationForKey:"), key)) return;
    id animation = ((msg_id_1_t)objc_msgSend)(C("CABasicAnimation"), S("animationWithKeyPath:"), NSSTR(axis));
    if (!animation) return;
    id point = ((msg_id_d_t)objc_msgSend)(C("NSNumber"), S("numberWithDouble:"), value);
    ((msg_void_1_t)objc_msgSend)(animation, S("setFromValue:"), point);
    ((msg_void_1_t)objc_msgSend)(animation, S("setToValue:"), point);
    ((msg_void_bool_t)objc_msgSend)(animation, S("setAdditive:"), relative);
    ((msg_void_bool_t)objc_msgSend)(animation, S("setRemovedOnCompletion:"), false);
    ((msg_void_1_t)objc_msgSend)(animation, S("setFillMode:"), NSSTR("both"));
    ((msg_void_2_t)objc_msgSend)(layer, S("addAnimation:forKey:"), animation, key);
}

static void n2i_place_content(id view, const char *role, const N2IContentLayout *layout) {
    bool isIcon = strcmp(role, "primary") == 0;
    bool isMessage = strcmp(role, "secondary") == 0;
    bool isTrailing = strcmp(role, "trailing") == 0;
    if (!isIcon && !isMessage && !isTrailing && strcmp(role, "leading") != 0) return;
    if (!responds(view, "layer")) return;
    id layer = ((msg_id_0_t)objc_msgSend)(view, S("layer"));
    if (!layer) return;
    if (isMessage) {
        // 连接提示以整个岛的中线为准，避免左侧图标把文字挤到右边。
        if (layout->fitStatusText)
            n2i_pin_axis(layer, "position.x", layout->profile->width * 0.5, false);
        n2i_pin_axis(layer, "position.y", -kMessageLift, true);
        n2i_style_message(view, layout);
        return;
    }
    // 标签保持系统的左右对齐，主图标使用左侧固定位置。
    CGPoint point = isIcon ? layout->iconCenter : layout->headerOffset;
    if (isTrailing) point.x = -point.x;
    n2i_pin_axis(layer, "position.x", point.x, !isIcon);
    n2i_pin_axis(layer, "position.y", point.y, !isIcon);
}

static dispatch_source_t gPollTimer      = NULL;
static id                gElemAssertion  = nil;
static id                gAlertAssertion = nil;
static id                gTapNotificationRequest = nil;
static id                gTapElementIdentity = nil;
static dispatch_source_t gTapRouteTimer = NULL;
static tap_interaction_orig_t gTapInteractionOriginal = NULL;
static bool               gTapInteractionHookInstalled = false;
static _Atomic bool      gRunning        = false;

static void clear_tap_route(void) {
    if (gTapRouteTimer) {
        dispatch_source_cancel(gTapRouteTimer);
        gTapRouteTimer = NULL;
    }
    if (gTapNotificationRequest) { objc_release(gTapNotificationRequest); gTapNotificationRequest = nil; }
    if (gTapElementIdentity) { objc_release(gTapElementIdentity); gTapElementIdentity = nil; }
}

static void tap_route_timeout_cb(void *context) {
    (void)context;
    clear_tap_route();
}

static void execute_original_notification_action(id request) {
    if (!request || !responds(request, "defaultAction")) return;
    id action = ((msg_id_0_t)objc_msgSend)(request, S("defaultAction"));
    if (!action) return;

    id app = ((msg_id_0_t)objc_msgSend)(C("UIApplication"), S("sharedApplication"));
    id notificationDispatcher = app ? ((msg_id_0_t)objc_msgSend)(app, S("notificationDispatcher")) : nil;
    id dispatcher = notificationDispatcher ? ((msg_id_0_t)objc_msgSend)(notificationDispatcher, S("dispatcher")) : nil;
    id destination = notificationDispatcher ? ((msg_id_0_t)objc_msgSend)(notificationDispatcher, S("bannerDestination")) : nil;
    if (!dispatcher || !destination || !responds(dispatcher,
        "destination:executeAction:forNotificationRequest:requestAuthentication:withParameters:completion:")) return;

    bool requiresAuthentication = responds(action, "requiresAuthentication")
        ? ((msg_bool_0_t)objc_msgSend)(action, S("requiresAuthentication")) : false;
    id parameters = responds(action, "behaviorParameters")
        ? ((msg_id_0_t)objc_msgSend)(action, S("behaviorParameters")) : nil;
    ((msg_void_obj_obj_obj_bool_obj_obj_t)objc_msgSend)(dispatcher,
        S("destination:executeAction:forNotificationRequest:requestAuthentication:withParameters:completion:"),
        destination, action, request, requiresAuthentication, parameters, nil);
}

// On iOS 27, SpringBoard calls this with interactionSource=1 for a container tap
// and 2 for the separate press action. Match the identity of the notification element
// so taps on other aperture activities keep their normal behavior.
static void clear_island_assertions(void);
static void tap_action_async_cb(void *ctx) {
    id request = (__bridge id)ctx;
    // 点击后立即收回灵动岛（不等 timeout）
    clear_island_assertions();
    if (request) {
        execute_original_notification_action(request);
        objc_release(request);
        return;
    }
    // 预览：没有原始通知请求 → 兜底打开本 App
    id wsCls = C("LSApplicationWorkspace");
    id ws = wsCls ? ((msg_id_0_t)objc_msgSend)(wsCls, S("defaultWorkspace")) : nil;
    if (ws && responds(ws, "openApplicationWithBundleID:")) {
        ((msg_void_1_t)objc_msgSend)(ws, S("openApplicationWithBundleID:"), NSSTR("com.shtm.notifytoisland"));
        rl_log(@"[N2I] tap -> open app (async)");
    } else {
        rl_log(@"[N2I] tap -> no request and no LSApplicationWorkspace");
    }
}

static void notif_island_interaction_hook(id self, SEL command, id identity,
                                           int64_t interactionSource, int64_t viewInteractionResult) {
    if (gTapInteractionOriginal) {
        gTapInteractionOriginal(self, command, identity, interactionSource, viewInteractionResult);
    }
    bool eq = false;
    // 系统传进来的是 element 本体（N2IActivityElement），不是 SBSAElementIdentification；
    // 用 clientIdentifier + elementIdentifier 比较（两边都有这两个方法）。
    if (identity && gTapElementIdentity &&
        responds(identity, "clientIdentifier") && responds(identity, "elementIdentifier") &&
        responds(gTapElementIdentity, "clientIdentifier") && responds(gTapElementIdentity, "elementIdentifier")) {
        id c1 = ((msg_id_0_t)objc_msgSend)(identity, S("clientIdentifier"));
        id c2 = ((msg_id_0_t)objc_msgSend)(gTapElementIdentity, S("clientIdentifier"));
        id e1 = ((msg_id_0_t)objc_msgSend)(identity, S("elementIdentifier"));
        id e2 = ((msg_id_0_t)objc_msgSend)(gTapElementIdentity, S("elementIdentifier"));
        eq = c1 && c2 && e1 && e2 &&
            ((msg_bool_obj_t)objc_msgSend)(c1, S("isEqualToString:"), c2) &&
            ((msg_bool_obj_t)objc_msgSend)(e1, S("isEqualToString:"), e2);
    } else if (identity && gTapElementIdentity && responds(identity, "isEqual:")) {
        eq = ((msg_bool_obj_t)objc_msgSend)(identity, S("isEqual:"), gTapElementIdentity);
    }
    rl_log(@"[N2I] tap hook src=%lld res=%lld running=%d hasReq=%d hasIdent=%d eq=%d",
          (long long)interactionSource, (long long)viewInteractionResult,
          (int)atomic_load(&gRunning), gTapNotificationRequest != nil,
          gTapElementIdentity != nil, (int)eq);
    if (!eq && identity && gTapElementIdentity) {
        id d1 = responds(identity, "description") ? ((msg_id_0_t)objc_msgSend)(identity, S("description")) : nil;
        id d2 = responds(gTapElementIdentity, "description") ? ((msg_id_0_t)objc_msgSend)(gTapElementIdentity, S("description")) : nil;
        const char *c1 = nsstr_utf8(d1); const char *c2 = nsstr_utf8(d2);
        rl_log(@"[N2I] tap ident cls=%s cid=%s eid=%s | ours cls=%s cid=%s eid=%s",
              rl_object_getClassName(identity) ?: "?",
              responds(identity, "clientIdentifier") ? nsstr_utf8(((msg_id_0_t)objc_msgSend)(identity, S("clientIdentifier"))) : "?",
              responds(identity, "elementIdentifier") ? nsstr_utf8(((msg_id_0_t)objc_msgSend)(identity, S("elementIdentifier"))) : "?",
              rl_object_getClassName(gTapElementIdentity) ?: "?",
              responds(gTapElementIdentity, "clientIdentifier") ? nsstr_utf8(((msg_id_0_t)objc_msgSend)(gTapElementIdentity, S("clientIdentifier"))) : "?",
              responds(gTapElementIdentity, "elementIdentifier") ? nsstr_utf8(((msg_id_0_t)objc_msgSend)(gTapElementIdentity, S("elementIdentifier"))) : "?");
        rl_log(@"[N2I] tap desc: %s | %s", c1 ?: "", c2 ?: "");
    }
    if (interactionSource != 1 || !atomic_load(&gRunning) || !gTapElementIdentity) return;
    if (!eq) return;

    // 不要在本 hook 里同步调 SpringBoard（hook 是 SpringBoard 主线程等我们返回的，同步调会卡住）；
    // 放到 tweak 自己的队列里异步做。
    id request = gTapNotificationRequest ? objc_retain(gTapNotificationRequest) : nil;
    clear_tap_route();
    dispatch_async_f(rl_tweak_queue(), (__bridge void *)request, tap_action_async_cb);
}

static bool install_notification_tap_hook(void) {
    if (gTapInteractionHookInstalled) return true;
    Class cls = C("SBSystemApertureViewController");
    SEL selector = S("_pushPendingInteractionResultForElementIdentity:interactionSource:viewInteractionResult:");
    Method method = cls ? rl_class_getInstanceMethod(cls, selector) : NULL;
    if (!method) return false;

    // Fail closed when this private method's shape differs from the iOS 27 signature
    // verified locally. In that case the element keeps SpringBoard's tap-to-app fallback.
    char *returnType = rl_method_copyReturnType(method);
    char *selfType = rl_method_copyArgumentType(method, 0);
    char *selectorType = rl_method_copyArgumentType(method, 1);
    char *identityType = rl_method_copyArgumentType(method, 2);
    char *sourceType = rl_method_copyArgumentType(method, 3);
    char *resultType = rl_method_copyArgumentType(method, 4);
    bool signatureMatches = rl_method_getNumberOfArguments(method) == 5 &&
        returnType && returnType[0] == 'v' &&
        selfType && selfType[0] == '@' && selectorType && selectorType[0] == ':' &&
        identityType && identityType[0] == '@' &&
        sourceType && strchr("qQliI", sourceType[0]) &&
        resultType && strchr("qQliI", resultType[0]);
    free(returnType); free(selfType); free(selectorType); free(identityType); free(sourceType); free(resultType);
    if (!signatureMatches) return false;

    IMP original = NULL;
    MSHookMessageEx(cls, selector, (IMP)notif_island_interaction_hook, &original);
    if (!original) return false;
    gTapInteractionOriginal = (tap_interaction_orig_t)original;
    gTapInteractionHookInstalled = true;
    return true;
}

// 后台卡片保护（参考 jinsb KeepRunning.m）：
// 在 app switcher 结束 App 前 SpringBoard 会问 -[SBDeviceApplicationSceneHandle prefersKillingInSwitcherDisabled]，
// 对本 App 回答 YES → 卡片被划掉但进程不会被结束（要看 STOP 只能进 App 点）。
static BOOL (*gSwitcherKillOrig)(id, SEL) = NULL;
static BOOL n2i_prefers_kill_disabled(id self, SEL cmd) {
    BOOL orig = gSwitcherKillOrig ? gSwitcherKillOrig(self, cmd) : NO;
    @try {
        id app = responds(self, "application") ? ((msg_id_0_t)objc_msgSend)(self, S("application")) : nil;
        id bid = app && responds(app, "bundleIdentifier") ? ((msg_id_0_t)objc_msgSend)(app, S("bundleIdentifier")) : nil;
        const char *s = bid ? nsstr_utf8(bid) : NULL;
        if (s && strcmp(s, "com.shtm.notifytoisland") == 0) return YES;
    } @catch (id e) { (void)e; }
    return orig;
}
static bool install_switcher_guard_hook(void) {
    static bool done = false;
    if (done) return true;
    Class cls = C("SBDeviceApplicationSceneHandle");
    SEL sel = S("prefersKillingInSwitcherDisabled");
    Method m = cls ? rl_class_getInstanceMethod(cls, sel) : NULL;
    if (!m) { rl_log(@"[N2I] switcher guard: method not found"); return false; }
    IMP original = NULL;
    MSHookMessageEx(cls, sel, (IMP)n2i_prefers_kill_disabled, &original);
    if (!original) return false;
    gSwitcherKillOrig = (BOOL (*)(id, SEL))original;
    done = true;
    rl_log(@"[N2I] switcher guard hook installed");
    return true;
}

static void clear_island_assertions(void) {
    clear_tap_route();
    id timeoutReason  = NSSTR("notif timeout");
    id replaceReason  = NSSTR("new notification arrived");
    SEL selInvalidate = S("invalidateWithReason:");

    // SAAssertion / SAUIAlertingAssertion 的 -isValid 与 -invalidateWithReason: 在 iOS 16 ~ 27.0.1 保持不变
    if (gAlertAssertion) {
        ((msg_cancel_prev_t)objc_msgSend)(C("NSObject"),
            S("cancelPreviousPerformRequestsWithTarget:selector:object:"),
            gAlertAssertion, selInvalidate, timeoutReason);
        if (((msg_bool_0_t)objc_msgSend)(gAlertAssertion, S("isValid"))) {
            ((msg_void_1_t)objc_msgSend)(gAlertAssertion, selInvalidate, replaceReason);
        }
        objc_release(gAlertAssertion);
        gAlertAssertion = nil;
    }

    if (gElemAssertion) {
        ((msg_cancel_prev_t)objc_msgSend)(C("NSObject"),
            S("cancelPreviousPerformRequestsWithTarget:selector:object:"),
            gElemAssertion, selInvalidate, timeoutReason);
        if (((msg_bool_0_t)objc_msgSend)(gElemAssertion, S("isValid"))) {
            ((msg_void_1_t)objc_msgSend)(gElemAssertion, selInvalidate, replaceReason);
        }
        objc_release(gElemAssertion);
        gElemAssertion = nil;
    }
}

// 【27.0.1 适配点 1】获取灵动岛注册器 (outRegistrar) 与底层控制器 (outRealController)
static void resolve_aperture_targets(id app, id *outRegistrar, id *outRealController) {
    *outRegistrar = nil;
    *outRealController = nil;
    if (!app) return;

    // [iOS 27.0.1 适配]
    // SpringBoard 删除了 -systemApertureControllerForMainDisplay，新增多屏协调器 -systemApertureCoordinator
    // （SBSystemApertureCoordinator 遵循 SAElementRegistering，直接支持 -registerElement:，
    // 并将 _sceneHoster / _systemAperturePresentableManager / _pillElementProvider / _systemApertureStateDumpService 收归其管理）
    if (responds(app, "systemApertureCoordinator")) {
        *outRegistrar = ((msg_id_0_t)objc_msgSend)(app, S("systemApertureCoordinator"));
    }

    // [iOS 16 ~ 27.0.1 通用主路径]
    // 通过 SBWindowSceneManager -> activeDisplayWindowScene -> systemApertureController 获取当前屏控制器
    // （-[SBWindowScene systemApertureController] 在 iOS 16.0.3 与 iOS 27.0.1 中均存在）
    id ctrl = nil;
    id wsm = ((msg_id_0_t)objc_msgSend)(app, S("windowSceneManager"));
    id ws  = wsm ? ((msg_id_0_t)objc_msgSend)(wsm, S("activeDisplayWindowScene")) : nil;
    if (responds(ws, "systemApertureController")) {
        ctrl = ((msg_id_0_t)objc_msgSend)(ws, S("systemApertureController"));
    }

    // [iOS 16.0.3 回退路径]（27.0.1 已删除此方法，通过 responds 守卫安全跳过）
    if (!ctrl && responds(app, "systemApertureControllerForMainDisplay")) {
        ctrl = ((msg_id_0_t)objc_msgSend)(app, S("systemApertureControllerForMainDisplay"));
    }

    // iOS 16 下没有 Coordinator，直接使用 SBSystemApertureController 作为注册器
    if (!*outRegistrar) *outRegistrar = ctrl;

    // [iOS 27.0.1 适配]
    // 27.0.1 中 SBWindowScene -systemApertureController 可能返回代理类 SBSystemApertureControllerProxy，
    // 代理类本身不含 _systemApertureViewController ivar，必须通过其 -controller 属性解包出底层 SBSystemApertureController
    if (responds(ctrl, "controller")) {
        id inner = ((msg_id_0_t)objc_msgSend)(ctrl, S("controller"));
        if (inner) ctrl = inner;
    }
    *outRealController = ctrl;
}

// 记录当前通知的内容提供者，用于在首次测量时区分图标、标题栏和正文。
static id gIslandProviders[5];
// Keep the system's own provided-view fit result. The bridge's remote super call
// uses objc_msgSendSuper2 with N2IActivityElement as the current class, so it
// starts at SBActivityProvidedContentElement's superclass implementation.
static const rl_layout *gN2ISizeFitLayout;
static const rl_layout *gN2IPreferredOutsetsLayout;
static uint64_t gN2IElementClassRemote;
static _Atomic unsigned gN2ISizeFitLogCount;
static _Atomic unsigned gN2IOutsetsLogCount;
static const rl_layout *n2i_outsets_layout_for_selector(Class base, const char *selectorName,
                                                        BOOL needsInsetsArgs, const char **encodingOut);

static void n2i_write_edge_values(uint8_t *registers, UIEdgeInsets insets) {
    const CGFloat values[] = { insets.top, insets.left, insets.bottom, insets.right };
    for (NSUInteger i = 0; i < 4; i++) memcpy(RL_Q(registers, i), &values[i], sizeof(values[i]));
}

static UIEdgeInsets n2i_read_edge_values(const uint8_t *registers) {
    CGFloat values[4] = {0};
    for (NSUInteger i = 0; i < 4; i++) memcpy(&values[i], RL_Q(registers, i), sizeof(values[i]));
    return UIEdgeInsetsMake(values[0], values[1], values[2], values[3]);
}

static UIEdgeInsets n2i_preferred_edge_outsets_super(id self, SEL cmd, int64_t layoutMode,
                                                      UIEdgeInsets suggested, UIEdgeInsets maximum) {
    UIEdgeInsets result = suggested;
    RLProxy *proxy = rl_as_proxy(self);
    uint64_t remoteSelf = proxy ? proxy.remote : (uint64_t)(__bridge void *)self;
    if (!gN2IPreferredOutsetsLayout || !gN2IElementClassRemote || !remoteSelf) return result;

    uint8_t frame[RL_FRAME] = {0}, returned[RL_FRAME] = {0};
    RL_X(frame, 2) = (uint64_t)layoutMode;
    n2i_write_edge_values(frame, suggested);
    n2i_write_edge_values(frame + 16 * 4, maximum);
    rl_call_from_local(gN2IPreferredOutsetsLayout, 2, rl_fn("objc_msgSendSuper2"), remoteSelf,
                       rl_sel(sel_getName(cmd)), gN2IElementClassRemote, frame, returned,
                       0, self, "preferredEdgeOutsetsForLayoutMode:suggestedOutsets:maximumOutsets:");
    result = n2i_read_edge_values(returned);
    return result;
}

static UIEdgeInsets n2i_preferred_edge_outsets(id self, SEL cmd, int64_t layoutMode,
                                                UIEdgeInsets suggested, UIEdgeInsets maximum) {
    UIEdgeInsets result = n2i_preferred_edge_outsets_super(self, cmd, layoutMode, suggested, maximum);
    if (layoutMode != preferred_island_layout_mode() || !responds(self, "layoutHost")) return result;

    // edgeOutsetsForSize: belongs to the element's SAUILayoutHosting object.
    // SBSystemApertureController is not a valid receiver for this selector.
    id layoutHost = ((msg_id_0_t)objc_msgSend)(self, S("layoutHost"));
    if (!layoutHost || !responds(layoutHost, "edgeOutsetsForSize:")) return result;
    const char *edgeTypes = NULL;
    const rl_layout *edgeLayout = n2i_outsets_layout_for_selector(rl_object_getClass(layoutHost),
                                                                  "edgeOutsetsForSize:", NO, &edgeTypes);
    RLProxy *hostProxy = rl_as_proxy(layoutHost);
    uint64_t remoteHost = hostProxy ? hostProxy.remote : 0;
    if (!edgeLayout || !remoteHost) {
        unsigned logIndex = atomic_fetch_add(&gN2IOutsetsLogCount, 1);
        if (logIndex < 8) rl_log(@"[N2I] layoutHost edgeOutsetsForSize unavailable (%s)", edgeTypes ?: "unsupported encoding");
        return result;
    }

    const N2IProfile *profile = gActiveLayout.profile;
    uint8_t frame[RL_FRAME] = {0}, returned[RL_FRAME] = {0};
    RL_X(frame, 0) = remoteHost;
    RL_X(frame, 1) = rl_sel("edgeOutsetsForSize:");
    CGFloat requested[2] = { profile->width, profile->height };
    memcpy(RL_Q(frame, 0), &requested[0], sizeof(requested[0]));
    memcpy(RL_Q(frame, 1), &requested[1], sizeof(requested[1]));
    rl_call_from_local(edgeLayout, 2, rl_fn("objc_msgSend"),
                       remoteHost, rl_sel("edgeOutsetsForSize:"), 0,
                       frame, returned, 0, layoutHost, "edgeOutsetsForSize:");
    result = n2i_read_edge_values(returned);

    unsigned logIndex = atomic_fetch_add(&gN2IOutsetsLogCount, 1);
    if (logIndex < 64) {
        rl_log(@"[N2I] preferredEdgeOutsets profile=%s mode=%lld target=%.1fx%.1f result=%.1f,%.1f,%.1f,%.1f",
               profile->name, (long long)layoutMode, profile->width, profile->height,
               result.top, result.left, result.bottom, result.right);
    }
    return result;
}

static const rl_layout *n2i_outsets_layout_for_selector(Class base, const char *selectorName,
                                                        BOOL needsInsetsArgs, const char **encodingOut) {
    SEL selector = S(selectorName);
    Method method = rl_class_getInstanceMethod(base, selector);
    const char *types = rl_method_getTypeEncoding(method);
    const rl_layout *layout = types ? rl_layout_for(types) : NULL;
    BOOL valid = layout && layout->ok && layout->ret.kind == RL_FP &&
                 layout->ret.n == 4 && layout->ret.elem == sizeof(CGFloat);
    if (needsInsetsArgs) {
        valid = valid && layout->nargs == 5 && layout->arg[2].kind == RL_INT &&
                layout->arg[3].kind == RL_FP && layout->arg[3].n == 4 &&
                layout->arg[3].elem == sizeof(CGFloat) &&
                layout->arg[4].kind == RL_FP && layout->arg[4].n == 4 &&
                layout->arg[4].elem == sizeof(CGFloat);
    } else {
        valid = valid && layout->nargs == 3 && layout->arg[2].kind == RL_FP &&
                layout->arg[2].n == 2 && layout->arg[2].elem == sizeof(CGFloat);
    }
    if (encodingOut) *encodingOut = valid ? types : NULL;
    return valid ? layout : NULL;
}
static CGSize n2i_size_fit_super(id self, SEL cmd, CGSize size, id providedView, int64_t layoutMode) {
    CGSize fitted = size;
    RLProxy *proxy = rl_as_proxy(self);
    uint64_t remoteSelf = proxy ? proxy.remote : (uint64_t)(__bridge void *)self;
    if (!gN2ISizeFitLayout || !gN2IElementClassRemote || !remoteSelf) return fitted;

    uint8_t frame[RL_FRAME] = {0}, result[RL_FRAME] = {0};
    memcpy(RL_Q(frame, 0), &size.width, sizeof(size.width));
    memcpy(RL_Q(frame, 1), &size.height, sizeof(size.height));
    RL_X(frame, 2) = (uint64_t)(__bridge void *)providedView;
    RL_X(frame, 3) = (uint64_t)layoutMode;
    rl_call_from_local(gN2ISizeFitLayout, 2, rl_fn("objc_msgSendSuper2"), remoteSelf,
                       rl_sel(sel_getName(cmd)), gN2IElementClassRemote, frame, result,
                       0, self, "sizeThatFitsSize:forProvidedView:inLayoutMode:");
    memcpy(&fitted.width, RL_Q(result, 0), sizeof(fitted.width));
    memcpy(&fitted.height, RL_Q(result, 1), sizeof(fitted.height));
    if (fitted.width <= 0.0 && size.width > 0.0) fitted.width = size.width;
    if (fitted.height <= 0.0 && size.height > 0.0) fitted.height = size.height;

    const char *role = "other";
    const char *roleNames[] = {"leading", "primary", "secondary", "trailing", "minimal"};
    RLProxy *viewProxy = rl_as_proxy(providedView);
    uint64_t viewRemote = viewProxy ? viewProxy.remote : (uint64_t)(__bridge void *)providedView;
    for (NSUInteger i = 0; i < sizeof(roleNames) / sizeof(roleNames[0]); i++) {
        id provider = gIslandProviders[i];
        if (!provider) continue;
        UIView *candidate = n2i_content_view(provider);
        if (!candidate) continue;
        RLProxy *candidateProxy = rl_as_proxy(candidate);
        uint64_t candidateRemote = candidateProxy ? candidateProxy.remote : (uint64_t)(__bridge void *)candidate;
        if (viewRemote && viewRemote == candidateRemote) {
            role = roleNames[i];
            // 有些视图在首次测量时才创建。只在定位尚未生效时补上，不延时重排。
            if (layoutMode == preferred_island_layout_mode())
                n2i_place_content(candidate, role, &gActiveLayout);
            if (strcmp(role, "primary") == 0 || strcmp(role, "minimal") == 0)
                n2i_apply_icon_radius(candidate, &gActiveLayout);
            break;
        }
    }

    // 尺寸与显示位置分开，显示后不再改写 frame。
    if (layoutMode == preferred_island_layout_mode()) {
        if (strcmp(role, "minimal") == 0 || strcmp(role, "primary") == 0) {
            fitted = gActiveLayout.icon;
        } else if (strcmp(role, "leading") == 0 || strcmp(role, "trailing") == 0) {
            fitted = gActiveLayout.header;
            if (size.width > 0.0) fitted.width = fmin(fitted.width, size.width);
        } else if (strcmp(role, "secondary") == 0) {
            fitted = gActiveLayout.body;
        }
    }
    unsigned logIndex = atomic_fetch_add(&gN2ISizeFitLogCount, 1);
    if (logIndex < 128) {
        rl_log(@"[N2I] sizeThatFits view=%s mode=%lld in=%.1fx%.1f out=%.1fx%.1f",
               role, (long long)layoutMode, size.width, size.height, fitted.width, fitted.height);
    }
    return fitted;
}

// 外边距和行距与首次测量保持一致。
static double n2i_customEdgeSpacing(id self, SEL cmd) {
    (void)self; (void)cmd;
    return gActiveLayout.profile->edge;
}
static double n2i_verticalItemSpacing(id self, SEL cmd) {
    (void)self; (void)cmd;
    return kRowSpacing;
}

static Class n2i_element_class(void) {
    static Class sub = Nil; static int tried = 0;
    if (tried) return sub; tried = 1;
    Class base = C("SBActivityProvidedContentElement");
    if (!base) return Nil;
    sub = rl_objc_allocateClassPair(base, "N2IActivityElement", 0);
    if (!sub) { rl_log(@"[N2I] subclass alloc failed"); return Nil; }
    rl_class_addMethod(sub, S("customEdgeSpacing"), (IMP)n2i_customEdgeSpacing, "d@:");
    rl_class_addMethod(sub, S("verticalItemSpacing"), (IMP)n2i_verticalItemSpacing, "d@:");
    SEL sizeFitSelector = S("sizeThatFitsSize:forProvidedView:inLayoutMode:");
    Method sizeFitMethod = rl_class_getInstanceMethod(base, sizeFitSelector);
    const char *sizeFitTypes = rl_method_getTypeEncoding(sizeFitMethod);
    const rl_layout *sizeFitLayout = sizeFitTypes ? rl_layout_for(sizeFitTypes) : NULL;
    if (sizeFitLayout && sizeFitLayout->ok && sizeFitLayout->nargs == 5 &&
        sizeFitLayout->ret.kind == RL_FP && sizeFitLayout->ret.n == 2 && sizeFitLayout->ret.elem == 8 &&
        sizeFitLayout->arg[2].kind == RL_FP && sizeFitLayout->arg[2].n == 2 && sizeFitLayout->arg[2].elem == 8 &&
        sizeFitLayout->arg[3].kind == RL_INT && sizeFitLayout->arg[3].type == '@' &&
        sizeFitLayout->arg[4].kind == RL_INT) {
        if (rl_class_addMethod(sub, sizeFitSelector, (IMP)n2i_size_fit_super, sizeFitTypes)) {
            gN2ISizeFitLayout = sizeFitLayout;
            gN2IElementClassRemote = rl_remote_class(sub);
            rl_log(@"[N2I] sizeThatFits diagnostic override installed (%s)", sizeFitTypes);
        } else {
            rl_log(@"[N2I] sizeThatFits diagnostic override could not be added");
        }
    } else {
        rl_log(@"[N2I] sizeThatFits diagnostic override skipped (unsupported encoding %s)", sizeFitTypes ?: "missing");
    }
    const char *outsetsTypes = NULL;
    gN2IPreferredOutsetsLayout = n2i_outsets_layout_for_selector(base,
        "preferredEdgeOutsetsForLayoutMode:suggestedOutsets:maximumOutsets:", YES, &outsetsTypes);
    if (gN2IPreferredOutsetsLayout) {
        if (rl_class_addMethod(sub, S("preferredEdgeOutsetsForLayoutMode:suggestedOutsets:maximumOutsets:"),
                               (IMP)n2i_preferred_edge_outsets, outsetsTypes)) {
            gN2IElementClassRemote = rl_remote_class(sub);
            rl_log(@"[N2I] preferredEdgeOutsets override installed (%s)", outsetsTypes);
        } else {
            gN2IPreferredOutsetsLayout = NULL;
            rl_log(@"[N2I] preferredEdgeOutsets override could not be added");
        }
    } else {
        rl_log(@"[N2I] preferredEdgeOutsets override skipped (unsupported encoding)");
    }
    rl_objc_registerClassPair(sub);
    rl_log(@"[N2I] subclass N2IActivityElement ready (%p)", sub);
    return sub;
}

typedef enum {
    N2IMessageStyle,
    N2IConnectedStyle,
    N2ISettingsPreviewStyle,
} N2IIslandStyle;

static void show_notification_in_dynamic_island(id titleNS, id bodyNS, id badgeNS, id iconImage,
                                                id sourceBundleNS, id sourceRequest, N2IIslandStyle style) {
    id app = ((msg_id_0_t)objc_msgSend)(C("UIApplication"), S("sharedApplication"));
    id registrar = nil;
    id ctrl = nil;
    resolve_aperture_targets(app, &registrar, &ctrl);
    if (!registrar || !ctrl) return;
    (void)install_notification_tap_hook();
    (void)install_switcher_guard_hook();

    // 以下两个核心 ivar 在 iOS 16.0.3 与 iOS 27.0.1 均保持原名不变：
    //   SBSystemApertureController._systemApertureViewController
    //   SBSystemApertureViewController._systemApertureManager
    id saVC = get_ivar_obj(ctrl, "_systemApertureViewController");
    id mgr  = get_ivar_obj(saVC, "_systemApertureManager");
    if (!mgr) return;

    clear_island_assertions();

    // 【27.0.1 适配点 2】元素标识类重命名
    //   - iOS 27.0.1: SBSAElementIdentification（_SBSystemApertureElementIdentification 已删除）
    //   - iOS 16.0.3: _SBSystemApertureElementIdentification
    // 两者初始化方法均为 -initWithClientIdentifier:elementIdentifier:
    id identCls = C("SBSAElementIdentification");
    if (!identCls) identCls = C("_SBSystemApertureElementIdentification");
    if (!identCls) return;

    // elementIdentifier 使用 Well-Known 最高级常量值 "systemApertureElementIdentifierLock"
    // （该常量字符串在 iOS 16.0.3 与 iOS 27.0.1 SpringBoardUIServices 中均保留；
    //  配合自定义 clientIdentifier，与系统真锁屏元素二元组不冲突，且稳居排序最前）
    id ident = ((msg_id_2_t)objc_msgSend)(
        ((msg_id_0_t)objc_msgSend)(identCls, S("alloc")),
        S("initWithClientIdentifier:elementIdentifier:"),
        sourceBundleNS && strlen(nsstr_utf8(sourceBundleNS)) > 0 ? sourceBundleNS : NSSTR("com.custom.purec.notif.island"),
        NSSTR("systemApertureElementIdentifierLock"));

    // The connection confirmation uses a one-off mini layout, independent of Settings.
    bool connected = style == N2IConnectedStyle;
    double displaySeconds = connected ? 2.5 : body_display_seconds(bodyNS);
    int layoutMode = preferred_island_layout_mode();
    const N2IProfile *profile = connected ? &kMiniProfile : n2i_selected_profile();
    CGRect sensor = responds(saVC, "minimumSensorRegionFrame")
        ? ((msg_rect_0_t)objc_msgSend)(saVC, S("minimumSensorRegionFrame")) : CGRectZero;
    id screen = ((msg_id_0_t)objc_msgSend)(C("UIScreen"), S("mainScreen"));
    CGRect screenBounds = ((msg_rect_0_t)objc_msgSend)(screen, S("bounds"));
    N2IContentLayout layout = n2i_content_layout(profile, sensor.size.width, screenBounds.size.width);
    layout.fitStatusText = connected;
    if (style == N2ISettingsPreviewStyle && !iconImage)
        iconImage = source_app_icon(NSSTR("com.shtm.notifytoisland"));
    bool isMini = profile == &kMiniProfile;
    bool isStandard = profile == &kStandardProfile;
    bool isLarge = profile == &kLargeProfile;
    rl_log(@"[N2I] profile=%s layout=%d compactProfile=%d expanded=%d requested=%.1fx%.1f edge=%.1f",
           profile->name, layoutMode, !isLarge, isLarge, profile->width, profile->height, profile->edge);

    // 【27.0.1 适配点 3】SBUISystemApertureImageContentProvider 继承链变化
    //   - iOS 16.0.3: 直接实现 -providedView 与 -setContentColor:
    //   - iOS 27.0.1: 改为继承 SBUISystemApertureAspectFittingContentProvider : SBUISystemApertureCustomContentProvider，
    //                 -providedView 由 CustomContentProvider 提供，-setContentColor: 由父类提供；
    //                 这里用 responds 守卫并兼容 _providedView，防止后续小版本调整
    id imgProvCls = C("SBUISystemApertureImageContentProvider");
    id mainIcon = nil;
    id minimal = nil;
    layout.hasAppIcon = iconImage != nil;
    if (iconImage) {
        mainIcon = ((msg_id_1_t)objc_msgSend)(((msg_id_0_t)objc_msgSend)(imgProvCls, S("alloc")), S("initWithImage:"), iconImage);
        minimal = ((msg_id_1_t)objc_msgSend)(((msg_id_0_t)objc_msgSend)(imgProvCls, S("alloc")), S("initWithImage:"), iconImage);
    } else {
        id sym = NSSTR(connected ? "checkmark.circle.fill" : "bell.badge.fill");
        id symbolColor = connected ? [C("UIColor") systemGreenColor] : [C("UIColor") systemOrangeColor];
        mainIcon = ((msg_id_1_t)objc_msgSend)(((msg_id_0_t)objc_msgSend)(imgProvCls, S("alloc")), S("initWithSystemImageName:"), sym);
        minimal = ((msg_id_1_t)objc_msgSend)(((msg_id_0_t)objc_msgSend)(imgProvCls, S("alloc")), S("initWithSystemImageName:"), sym);
        if (responds(mainIcon, "setContentColor:")) ((msg_void_1_t)objc_msgSend)(mainIcon, S("setContentColor:"), symbolColor);
        if (responds(minimal, "setContentColor:")) ((msg_void_1_t)objc_msgSend)(minimal, S("setContentColor:"), symbolColor);
    }

    // Match the notification icon in the lower row to the three fixed profiles.
    {
        id iconProvs[2] = { mainIcon, minimal };
        for (int i = 0; i < 2; i++) {
            if (iconProvs[i] && responds(iconProvs[i], "setExplicitIntrinsicSize:")) {
                ((msg_void_size_t)objc_msgSend)(iconProvs[i], S("setExplicitIntrinsicSize:"), layout.icon);
            }
            if (iconImage) n2i_apply_icon_radius(n2i_content_view(iconProvs[i]), &layout);
        }
    }

    // SBUISystemApertureTextContentProvider & SBUISystemApertureContentProvider 在 16 ~ 27.0.1 签名完全一致
    id txtProvCls = C("SBUISystemApertureTextContentProvider");
    id messageFont = ((msg_id_d_t)objc_msgSend)(C("UIFont"), S("systemFontOfSize:"), profile->messageFontSize);
    id headerFont = ((msg_id_d_t)objc_msgSend)(C("UIFont"), S("systemFontOfSize:"), profile->headerFontSize);
    // 连接成功时保留相机两侧的布局占位，两个标签都留空。
    id nowText = nil, sourceName = nil;
    if (!connected) {
        nowText = NSSTR("现在");
        sourceName = source_app_display_name(sourceBundleNS);
        if (!sourceName || !*nsstr_utf8(sourceName)) sourceName = badgeNS ? badgeNS : NSSTR("通知");
        sourceName = island_limit_text(sourceName, isMini ? 10 : isStandard ? 14 : 18);
    }
    id nowColor = NTIslandColor(C("UIColor"), layout.appearance.colors[NTIslandNow]);
    id appColor = NTIslandColor(C("UIColor"), layout.appearance.colors[NTIslandAppName]);
    id leading = island_text_provider(txtProvCls, nowText, headerFont, nowColor, 2, 1, NSTextAlignmentRight);
    id trailing = island_text_provider(txtProvCls, sourceName, headerFont, appColor, 3, 1, NSTextAlignmentLeft);
    id primary = mainIcon;
    n2i_place_content(n2i_content_view(leading), "leading", &layout);
    n2i_place_content(n2i_content_view(trailing), "trailing", &layout);
    n2i_place_content(n2i_content_view(primary), "primary", &layout);

    id contentTitle = titleNS && *nsstr_utf8(titleNS) ? titleNS : NSSTR("新消息");
    id contentBody = bodyNS ? bodyNS : NSSTR("");
    id notificationText = nil;
    if (isMini) {
        notificationText = island_compact_line(contentTitle, contentBody);
    } else if (*nsstr_utf8(contentBody)) {
        notificationText = island_join_lines(contentTitle, contentBody);
    } else {
        notificationText = contentTitle;
    }
    id secondary = island_text_provider(txtProvCls, notificationText, messageFont,
        NTIslandColor(C("UIColor"), layout.appearance.colors[NTIslandTitle]), 3, isMini ? 1 : 2,
        layout.fitStatusText ? NSTextAlignmentCenter : NSTextAlignmentLeft);
    NSUInteger bodyLength = bodyNS && responds(bodyNS, "length") ? ((msg_uint_0_t)objc_msgSend)(bodyNS, S("length")) : 0;
    // 迷你款的全角冒号和双行款的换行都只占一个 UTF-16 单元。
    if (bodyLength) layout.bodyStart = ((msg_uint_0_t)objc_msgSend)(contentTitle, S("length")) + 1;
    n2i_place_content(n2i_content_view(secondary), "secondary", &layout);
    id provider = ((msg_id_0_t)objc_msgSend)(((msg_id_0_t)objc_msgSend)(C("SBUISystemApertureContentProvider"), S("alloc")), S("init"));
    ((msg_void_1_t)objc_msgSend)(provider, S("setLeadingContentViewProvider:"), leading);
    ((msg_void_1_t)objc_msgSend)(provider, S("setMinimalContentViewProvider:"), minimal);
    ((msg_void_1_t)objc_msgSend)(provider, S("setPrimaryContentViewProvider:"), primary);
    ((msg_void_1_t)objc_msgSend)(provider, S("setSecondaryContentViewProvider:"), secondary);
    ((msg_void_1_t)objc_msgSend)(provider, S("setTrailingContentViewProvider:"), trailing);

    // 初始化和注册时都可能同步测量内容，先一次性确定本条通知的布局。
    gActiveLayout = layout;
    gIslandProviders[0] = leading;
    gIslandProviders[1] = primary;
    gIslandProviders[2] = secondary;
    gIslandProviders[3] = trailing;
    gIslandProviders[4] = minimal;

    // SBActivityProvidedContentElement 在 iOS 16 ~ 27.0.1 保持原名及构造/布局方法不变
    // LayoutMode 宿主枚举：1=minimal, 2=compact, 3=custom
    Class elemCls = n2i_element_class();
    if (!elemCls) elemCls = C("SBActivityProvidedContentElement");
    id elem = ((msg_id_2_t)objc_msgSend)(
        ((msg_id_0_t)objc_msgSend)((id)elemCls, S("alloc")),
        S("initWithIdentifier:contentProvider:"), ident, provider);
    ((msg_void_i_t)objc_msgSend)(elem, S("setMinimumSupportedLayoutMode:"), layoutMode);
    ((msg_void_i_t)objc_msgSend)(elem, S("setMaximumSupportedLayoutMode:"), layoutMode);
    ((msg_void_i_t)objc_msgSend)(elem, S("setPreferredLayoutMode:"), layoutMode);

    // 【27.0.1 增强适配点 4】27.0.1 新增紧急/显著度标记（影响 SBSystemApertureElementAuthorityDelegate 的
    // systemApertureApertureElementAuthority:isElementUrgentlyVisible: 判定，可进一步确保抢占置顶）
    if (responds(elem, "setUrgent:")) {
        ((msg_void_bool_t)objc_msgSend)(elem, S("setUrgent:"), true);
    }
    if (responds(elem, "setProminent:")) {
        ((msg_void_bool_t)objc_msgSend)(elem, S("setProminent:"), isLarge);
    }
    // Keep the source app identity. If the tap bridge is installed, it dispatches the
    // original notification action itself and suppresses the duplicate system app launch.
    // On unsupported OS versions preserve the existing tap-to-app behavior.
    if (responds(elem, "setDisablesTapToApp:")) {
        ((msg_void_bool_t)objc_msgSend)(elem, S("setDisablesTapToApp:"), gTapInteractionHookInstalled);
    }
    if (responds(elem, "setDisablesTapToAppWhenCompactOrMinimal:")) {
        ((msg_void_bool_t)objc_msgSend)(elem, S("setDisablesTapToAppWhenCompactOrMinimal:"), gTapInteractionHookInstalled);
    }

    // 注册元素：iOS 27 走 SBSystemApertureCoordinator -registerElement:，iOS 16 走 SBSystemApertureController -registerElement:
    id elemAssertion = ((msg_id_1_t)objc_msgSend)(registrar, S("registerElement:"), elem);
    if (elemAssertion) gElemAssertion = objc_retain(elemAssertion);
    if (elemAssertion && gTapInteractionHookInstalled) {
        // 预览（sourceRequest == nil）也要记 identity：点到时走「打开 App」兜底
        if (sourceRequest) gTapNotificationRequest = objc_retain(sourceRequest);
        gTapElementIdentity = objc_retain(ident);
        gTapRouteTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, rl_tweak_queue());
        if (gTapRouteTimer) {
            dispatch_source_set_timer(gTapRouteTimer,
                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(displaySeconds * NSEC_PER_SEC)),
                DISPATCH_TIME_FOREVER, 100 * NSEC_PER_MSEC);
            dispatch_source_set_event_handler_f(gTapRouteTimer, tap_route_timeout_cb);
            dispatch_resume(gTapRouteTimer);
        }
    }

    // SAUISystemApertureManager -elementViewControllerForElement: 在 iOS 16 ~ 27.0.1 保持不变
    id evc = ((msg_id_1_t)objc_msgSend)(mgr, S("elementViewControllerForElement:"), elem);
    id alertAssertion = nil;
    if (evc && isLarge) {
        // 【27.0.1 适配点 5】主动弹出 Alert 方法签名变更
        //   - iOS 27.0.1: -alertWithReason: 已移除，改为 -alertWithReason:implicitlyDismissable:
        //   - iOS 16.0.3: -alertWithReason:
        //   - 两代通用兜底: -systemManagedAlertingActivityAssertionWithReason:
        if (responds(evc, "alertWithReason:implicitlyDismissable:")) {
            alertAssertion = ((msg_id_obj_bool_t)objc_msgSend)(
                evc, S("alertWithReason:implicitlyDismissable:"), NSSTR("pure-c notif popup"), true);
        } else if (responds(evc, "alertWithReason:")) {
            alertAssertion = ((msg_id_1_t)objc_msgSend)(
                evc, S("alertWithReason:"), NSSTR("pure-c notif popup"));
        } else if (responds(evc, "systemManagedAlertingActivityAssertionWithReason:")) {
            alertAssertion = ((msg_id_1_t)objc_msgSend)(
                evc, S("systemManagedAlertingActivityAssertionWithReason:"), NSSTR("pure-c notif popup"));
        }
    }

    id timeoutReason  = NSSTR("notif timeout");
    SEL selInvalidate = S("invalidateWithReason:");
    SEL selPerfDelay  = S("performSelector:withObject:afterDelay:");

    // SAAutomaticallyInvalidatingAssertion -setAutomaticallyInvalidatable: 在 iOS 16 ~ 27.0.1 保持不变
    if (alertAssertion) {
        gAlertAssertion = objc_retain(alertAssertion);
        if (responds(gAlertAssertion, "setAutomaticallyInvalidatable:")) {
            ((msg_void_bool_t)objc_msgSend)(gAlertAssertion, S("setAutomaticallyInvalidatable:"), false);
        }
        ((msg_perf_delay_t)objc_msgSend)(gAlertAssertion, selPerfDelay, selInvalidate, timeoutReason, displaySeconds);
    }
    if (gElemAssertion) {
        ((msg_perf_delay_t)objc_msgSend)(gElemAssertion, selPerfDelay, selInvalidate, timeoutReason, displaySeconds);
    }

    objc_release(elem);
    objc_release(provider);
    objc_release(trailing);
    objc_release(secondary);
    objc_release(primary);
    objc_release(minimal);
    objc_release(leading);
    objc_release(ident);
}

// 纯 C 定时回调（无 ObjC Block / 无自定义 ObjC 类 / 零新加 IMP）
// [iOS 16.0.3 & iOS 27.0.1 验证结果]
// 以下所有通知分发队列类及 selector 在 27.0.1 中 100% 保持原样：
//   SpringBoard -notificationDispatcher
//   SBNCNotificationDispatcher -dispatcher / -bannerDestination
//   NCNotificationDispatcher -alertQueue
//   NCNotificationAlertQueue -destinationsRegistry / -queue
//   NCNotificationDestinationsRegistry -setDestination:ready:
//   NCNotificationCollapsingQueue -peekNextNotificationRequest / -removeNotificationRequest:
//   NCNotificationRequest -alertOptions / -sb_shouldSuppressAlert / -content / -sectionIdentifier
//   NCNotificationContent -header / -defaultHeader / -title / -subtitle / -message / -icon
int inj_target_alive(void);
extern uint64_t g_inj_sbpid;
static int g_lastSbPid = 0;
static void poll_alert_queue_cb(void *context) {
    (void)context;
    void *pool = objc_autoreleasePoolPush();
    // SpringBoard 重启检测：pid 变了/进程没了 → 桥已失效，本轮直接跳过（不调任何 SB 侧代码）
    if (g_lastSbPid && (!g_inj_sbpid || (pid_t)g_inj_sbpid != (pid_t)g_lastSbPid)) {
        rl_log(@"[N2I] SpringBoard restarted (%d -> %llu) - bridge dead, re-START required", g_lastSbPid, (unsigned long long)g_inj_sbpid);
        atomic_store(&gRunning, false);
        objc_autoreleasePoolPop(pool);
        return;
    }
    g_lastSbPid = (int)g_inj_sbpid;
    if (g_inj_sbpid && !inj_target_alive()) {
        rl_log(@"[N2I] SpringBoard process gone - bridge dead");
        atomic_store(&gRunning, false);
        objc_autoreleasePoolPop(pool);
        return;
    }

    id app   = ((msg_id_0_t)objc_msgSend)(C("UIApplication"), S("sharedApplication"));
    id nd    = app ? ((msg_id_0_t)objc_msgSend)(app, S("notificationDispatcher")) : nil;
    id disp  = nd  ? ((msg_id_0_t)objc_msgSend)(nd, S("dispatcher")) : nil;
    id bdest = nd  ? ((msg_id_0_t)objc_msgSend)(nd, S("bannerDestination")) : nil;
    id aq    = disp ? ((msg_id_0_t)objc_msgSend)(disp, S("alertQueue")) : nil;
    if (!aq || !bdest) { objc_autoreleasePoolPop(pool); return; }

    // 1. 保持 bannerDestination 处于 ready=NO（锁屏/解锁后自动维持，原生横幅完全不创建，且通知中心记录与提示音正常）
    id aqReg = ((msg_id_0_t)objc_msgSend)(aq, S("destinationsRegistry"));
    if (aqReg) {
        ((msg_void_obj_bool_t)objc_msgSend)(aqReg, S("setDestination:ready:"), bdest, false);
    }

    // 2. 直接从 NCNotificationAlertQueue.queue 取出排队的原始 NCNotificationRequest
    id queue = ((msg_id_0_t)objc_msgSend)(aq, S("queue"));
    id req   = queue ? ((msg_id_0_t)objc_msgSend)(queue, S("peekNextNotificationRequest")) : nil;
    if (!req) {
        objc_autoreleasePoolPop(pool);
        return;
    }

    // 先 retain 再出队，防止被 queue 立即释放
    objc_retain(req);
    ((msg_void_1_t)objc_msgSend)(queue, S("removeNotificationRequest:"), req);

    // 3. 遵守勿扰/专注模式静默策略
    id alertOpts = ((msg_id_0_t)objc_msgSend)(req, S("alertOptions"));
    bool optSup  = alertOpts ? ((msg_bool_0_t)objc_msgSend)(alertOpts, S("shouldSuppress")) : false;
    bool sbSup   = ((msg_bool_0_t)objc_msgSend)(req, S("sb_shouldSuppressAlert"));
    if (!optSup && !sbSup) {
        id content  = ((msg_id_0_t)objc_msgSend)(req, S("content"));
        id header   = content ? ((msg_id_0_t)objc_msgSend)(content, S("header")) : nil;
        if (!header || strlen(nsstr_utf8(header)) == 0) {
            header = content ? ((msg_id_0_t)objc_msgSend)(content, S("defaultHeader")) : nil;
        }
        id title    = content ? ((msg_id_0_t)objc_msgSend)(content, S("title")) : nil;
        id subtitle = content ? ((msg_id_0_t)objc_msgSend)(content, S("subtitle")) : nil;
        id message  = content ? ((msg_id_0_t)objc_msgSend)(content, S("message")) : nil;
        id notificationIcon = content ? ((msg_id_0_t)objc_msgSend)(content, S("icon")) : nil;
        id secID    = ((msg_id_0_t)objc_msgSend)(req, S("sectionIdentifier"));
        id appName  = source_app_display_name(secID);
        if ((!appName || !*nsstr_utf8(appName)) && header && *nsstr_utf8(header)) appName = header;
        id appIcon  = source_app_icon(secID);
        if (!appIcon) appIcon = notificationIcon;

        bool hasTitle  = (title && strlen(nsstr_utf8(title)) > 0);
        bool hasHeader = (header && strlen(nsstr_utf8(header)) > 0);
        bool hasSub    = (subtitle && strlen(nsstr_utf8(subtitle)) > 0);

        id displayTitle = hasTitle ? title : ((appName && *nsstr_utf8(appName)) ? appName : (hasHeader ? header : secID));
        id displayBadge = (hasTitle && appName && *nsstr_utf8(appName)) ? appName : NSSTR("通知");
        id displayBody  = message;
        if (hasSub) {
            id sep = ((msg_id_1_t)objc_msgSend)(subtitle, S("stringByAppendingString:"), NSSTR(" · "));
            displayBody = ((msg_id_1_t)objc_msgSend)(sep, S("stringByAppendingString:"), message ? message : NSSTR(""));
        }

        // 4. 播放提示音：真实音效信息在 NCNotificationSound.alertConfiguration（TLAlertConfiguration）里，
        //    取 toneIdentifier → TLToneManager 查文件 → 本地 AudioServices 播（不碰 SB 主线程）
        {
            typedef uint32_t (*msg_u32_0_t)(id, SEL);
            typedef int64_t  (*msg_i64_0_t)(id, SEL);
            id snd = responds(req, "sound") ? ((msg_id_0_t)objc_msgSend)(req, S("sound")) : nil;
            id cfg = snd && responds(snd, "alertConfiguration") ? ((msg_id_0_t)objc_msgSend)(snd, S("alertConfiguration")) : nil;
            id tid = cfg && responds(cfg, "toneIdentifier") ? ((msg_id_0_t)objc_msgSend)(cfg, S("toneIdentifier")) : nil;
            id turl = cfg && responds(cfg, "externalToneFileURL") ? ((msg_id_0_t)objc_msgSend)(cfg, S("externalToneFileURL")) : nil;
            id tname = cfg && responds(cfg, "toneFileName") ? ((msg_id_0_t)objc_msgSend)(cfg, S("toneFileName")) : nil;
            rl_log(@"[N2I] sound cfg: tone=%s file=%s url=%s",
                  tid ? nsstr_utf8(tid) : "", tname ? nsstr_utf8(tname) : "", turl ? nsstr_utf8([turl description]) : "");

            // App 没设通知声时：alertConfiguration 存在但 toneIdentifier/toneFileName/externalToneFileURL 全空
            //（或 toneIdentifier == "<none>"）→ 静音，不要掉进 1005 兜底
            const char *tids = tid ? nsstr_utf8(tid) : "";
            bool toneNone = (tids[0] != '\0' && strcmp(tids, "<none>") == 0);
            uint32_t ssid0 = snd && responds(snd, "systemSoundID") ? ((msg_u32_0_t)objc_msgSend)(snd, S("systemSoundID")) : 0;
            // 注意：普通通知（App 没自定义音）toneIdentifier 就是空串，不是静音——
            // 系统会用 alertType 的当前音（type 17 → 默认通知音）。只有 "<none>" 才是显式静音。
            bool silentCfg = toneNone || (snd == nil);   // App 根本没带 sound 对象 → 静音
            if (snd == nil) rl_log(@"[N2I] sound: no sound object -> silent");
            if (silentCfg) rl_log(@"[N2I] sound: silent (app has no notification sound)");

            NSString *path = nil;
            if (turl && [turl isKindOfClass:[NSURL class]] && [turl isFileURL]) path = [(NSURL *)turl path];
            if (!path && tid && *nsstr_utf8(tid)) {
                id mgrCls = C("TLToneManager");
                id mgr = mgrCls && responds(mgrCls, "sharedToneManager") ? ((msg_id_0_t)objc_msgSend)(mgrCls, S("sharedToneManager")) : nil;
                if (mgr && responds(mgr, "filePathForToneIdentifier:")) {
                    id tp = ((msg_id_1_t)objc_msgSend)(mgr, S("filePathForToneIdentifier:"), tid);
                    if (tp) path = [NSString stringWithUTF8String:nsstr_utf8(tp)];
                }
            }
            bool played = false;
            if (!silentCfg && path.length && [[NSFileManager defaultManager] fileExistsAtPath:path]) {
                SystemSoundID sid = 0;
                NSURL *u = [NSURL fileURLWithPath:path];
                if (AudioServicesCreateSystemSoundID((__bridge CFURLRef)u, &sid) == kAudioServicesNoError) {
                    AudioServicesPlaySystemSound(sid);
                    AudioServicesAddSystemSoundCompletion(sid, NULL, NULL, _n2i_sound_dispose_cb, NULL);
                    played = true;
                    rl_log(@"[N2I] sound: file=%s", path.UTF8String);
                }
            }
            if (!silentCfg && !played && ssid0 > 0) {
                AudioServicesPlaySystemSound(ssid0); played = true; rl_log(@"[N2I] sound: ssid=%u", (unsigned)ssid0);
            }
            // 兜底：用系统「通知」默认音（TLToneManager 当前 alertType=17 的 tone，通常是 texttone:App Notification
            // → sms-received1.caf）。之前随便用的 1005 是别的系统音（滋滋声），已去掉。
            if (!silentCfg && !played) {
                NSString *defPath = nil;
                id mgrCls = C("TLToneManager");
                id mgr = mgrCls && responds(mgrCls, "sharedToneManager") ? ((msg_id_0_t)objc_msgSend)(mgrCls, S("sharedToneManager")) : nil;
                if (mgr && responds(mgr, "currentToneIdentifierForAlertType:topic:")) {
                    typedef id (*msg_id_i_id_t)(id, SEL, long, id);
                    typedef long (*msg_l_0_t)(id, SEL);
                    long alertType = 17;
                    if (cfg && responds(cfg, "type")) {
                        long t = ((msg_l_0_t)objc_msgSend)(cfg, S("type"));
                        if (t >= 1 && t <= 29) alertType = t;
                    }
                    id topic = cfg && responds(cfg, "topic") ? ((msg_id_0_t)objc_msgSend)(cfg, S("topic")) : nil;
                    id cur = ((msg_id_i_id_t)objc_msgSend)(mgr, S("currentToneIdentifierForAlertType:topic:"), alertType, topic);
                    rl_log(@"[N2I] sound: default lookup type=%ld cur=%s", alertType, cur ? nsstr_utf8(cur) : "");
                    if (cur && responds(mgr, "filePathForToneIdentifier:")) {
                        id tp = ((msg_id_1_t)objc_msgSend)(mgr, S("filePathForToneIdentifier:"), cur);
                        if (tp) defPath = [NSString stringWithUTF8String:nsstr_utf8(tp)];
                    }
                }
                if (!defPath.length) defPath = @"/System/Library/Audio/UISounds/sms-received1.caf";
                if ([[NSFileManager defaultManager] fileExistsAtPath:defPath]) {
                    SystemSoundID sid = 0;
                    NSURL *u = [NSURL fileURLWithPath:defPath];
                    if (AudioServicesCreateSystemSoundID((__bridge CFURLRef)u, &sid) == kAudioServicesNoError) {
                        AudioServicesPlaySystemSound(sid);
                        AudioServicesAddSystemSoundCompletion(sid, NULL, NULL, _n2i_sound_dispose_cb, NULL);
                        played = true;
                        rl_log(@"[N2I] sound: default=%s", defPath.UTF8String);
                    }
                }
            }
        }

        // 5. 弹出到灵动岛
        show_notification_in_dynamic_island(displayTitle, displayBody, displayBadge, appIcon, secID, req, N2IMessageStyle);
    }

    objc_release(req);
    objc_autoreleasePoolPop(pool);
}

static void show_connected_preview(void) {
    void *pool = objc_autoreleasePoolPush();
    NSString *status = NSLocalizedStringWithDefaultValue(@"home.connected", nil, NSBundle.mainBundle, @"连接成功", nil);
    show_notification_in_dynamic_island(
        NSSTR(status.UTF8String), nil, nil, nil, nil, nil, N2IConnectedStyle);
    objc_autoreleasePoolPop(pool);
}

static void start_on_main_cb(void *context) {
    (void)context;
    if (gPollTimer) { atomic_store(&gRunning, true); return; }
    gPollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (!gPollTimer) return;
    dispatch_source_set_timer(gPollTimer, DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC, 10 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler_f(gPollTimer, poll_alert_queue_cb);
    dispatch_resume(gPollTimer);
    atomic_store(&gRunning, true);
    (void)install_switcher_guard_hook();
    show_connected_preview();
}

static void stop_on_main_cb(void *context) {
    (void)context;
    void *pool = objc_autoreleasePoolPush();
    if (gPollTimer) {
        dispatch_source_cancel(gPollTimer);
        gPollTimer = NULL;
    }
    clear_island_assertions();
    atomic_store(&gRunning, false);
    // 优雅恢复原生顶部横幅就绪态
    id app   = ((msg_id_0_t)objc_msgSend)(C("UIApplication"), S("sharedApplication"));
    id nd    = app ? ((msg_id_0_t)objc_msgSend)(app, S("notificationDispatcher")) : nil;
    id disp  = nd  ? ((msg_id_0_t)objc_msgSend)(nd, S("dispatcher")) : nil;
    id bdest = nd  ? ((msg_id_0_t)objc_msgSend)(nd, S("bannerDestination")) : nil;
    id aq    = disp ? ((msg_id_0_t)objc_msgSend)(disp, S("alertQueue")) : nil;
    id aqReg = aq  ? ((msg_id_0_t)objc_msgSend)(aq, S("destinationsRegistry")) : nil;
    if (aqReg && bdest) {
        ((msg_void_obj_bool_t)objc_msgSend)(aqReg, S("setDestination:ready:"), bdest, true);
    }
    objc_autoreleasePoolPop(pool);
}

// A settings preview uses the same element registration path as a real notification.
// It is only available while the notification route is active, so changing a size
// never silently starts the SpringBoard bridge.
static void preview_on_main_cb(void *context) {
    (void)context;
    if (!atomic_load(&gRunning)) return;
    void *pool = objc_autoreleasePoolPush();
    show_notification_in_dynamic_island(
        NSSTR("NotifyToisland 预览"),
        NSSTR("灵动岛尺寸已应用 · 通知内容预览 · 长正文会自动向左滚动"),
        NSSTR("预览"),
        nil,
        nil,
        nil,
        N2ISettingsPreviewStyle);
    objc_autoreleasePoolPop(pool);
}

bool preview_notif_to_island(void) {
    if (!atomic_load(&gRunning)) return false;
    extern int inj_target_alive(void);
    extern uint64_t g_inj_sbpid;
    if (g_inj_sbpid && !inj_target_alive()) {
        rl_log(@"[N2I] preview skipped: SpringBoard bridge dead (re-START to re-inject)");
        return false;
    }
    dispatch_async_f(rl_tweak_queue(), NULL, preview_on_main_cb);
    return true;
}

void start_notif_to_island(void) { dispatch_async_f(dispatch_get_main_queue(), NULL, start_on_main_cb); }
void stop_notif_to_island(void)  { dispatch_async_f(dispatch_get_main_queue(), NULL, stop_on_main_cb); }
bool notif_to_island_is_running(void) { return atomic_load(&gRunning); }

// Restore native banner delivery before the app removes the Jinsb bridge during termination.
void stop_notif_to_island_and_wait(void) {
    if (rl_on_tweak_thread()) stop_on_main_cb(NULL);
    else dispatch_sync_f(rl_tweak_queue(), NULL, stop_on_main_cb);
}
