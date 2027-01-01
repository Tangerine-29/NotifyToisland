#import <UIKit/UIKit.h>
#import "NTIslandAppearance.h"

NS_ASSUME_NONNULL_BEGIN
/// Foreground, in-app notification. Its owner supplies the action for the displayed message.
@interface NTMessagePill : UIControl
- (void)configureWithTitle:(NSString *)title body:(NSString *)body
    NS_SWIFT_NAME(configure(title:body:));
- (void)configurePreviewForSize:(NSString *)size appearance:(NTIslandAppearance)style;
- (void)restartScrolling;
@end
NS_ASSUME_NONNULL_END
