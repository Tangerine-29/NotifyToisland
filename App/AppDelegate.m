#import "AppDelegate.h"
#import "Bridge.h"
#import "Prefs.h"
#import "KeepRunning.h"
#import <signal.h>

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    prefs_keep_copy();
    // 完整 KeepRunning 默认开启（jinsb 的开关默认值是 NO，我们这里默认打开）
    [NSUserDefaults.standardUserDefaults registerDefaults:@{ @"keepRunning": @YES, @"startAfterRestart": @YES }];
    keep_launched();
    signal(SIGTERM, SIG_IGN);
    static dispatch_source_t termSource;
    termSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    dispatch_source_set_event_handler(termSource, ^{
        extern void stop_notif_to_island_and_wait(void);
        extern void rl_hooks_remove_all(void);
        if (g_rl_ready) { stop_notif_to_island_and_wait(); rl_hooks_remove_all(); }
        exit(0);
    });
    dispatch_resume(termSource);

    return YES;
}
- (void)application:(UIApplication *)application handleEventsForBackgroundURLSession:(NSString *)identifier completionHandler:(void (^)(void))done {
    keep_session_events(identifier, done);
}
- (UISceneConfiguration *)application:(UIApplication *)application
configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession
options:(UISceneConnectionOptions *)options {
    UISceneConfiguration *configuration = [[UISceneConfiguration alloc] initWithName:@"Default Configuration"
                                                                            sessionRole:connectingSceneSession.role];
    configuration.delegateClass = NSClassFromString(@"NotifySceneDelegate");
    return configuration;
}
- (void)applicationWillTerminate:(UIApplication *)application {
    extern void stop_notif_to_island_and_wait(void);
    extern void rl_hooks_remove_all(void);
    if (g_rl_ready) { stop_notif_to_island_and_wait(); rl_hooks_remove_all(); }
}
@end
