#import "AppDelegate.h"
#import "Bridge.h"
#import "Prefs.h"
#import <signal.h>

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    prefs_keep_copy();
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
