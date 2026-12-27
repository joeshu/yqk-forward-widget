#import "AppDelegate.h"
#import "HostMemoryBudgetCoordinator.h"
#import "HostRuntimeLifecycleCoordinator.h"
#import "RootViewController.h"
#import "RootViewController_Internal.h"
#import "HostTheme.h"
#import "HostImageLoader.h"
#import "MediaMetadataCache.h"
#import "XMLTVStore.h"
#import "RuntimeDiagnostics.h"
#import "HostPerfMetrics.h"
#import "PlaybackCoordinator.h"
#import <stdatomic.h>
#import "HostPlaybackNetworkMonitor.h"
#import <UserNotifications/UserNotifications.h>
#import <mach/mach.h>

@interface HostNavigationController : UINavigationController
@end

@implementation HostNavigationController
- (BOOL)shouldAutorotate { return self.topViewController.shouldAutorotate; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return self.topViewController.supportedInterfaceOrientations; }
@end

@interface AppDelegate () <UNUserNotificationCenterDelegate>
@end

@implementation AppDelegate

- (NSDictionary *)diagnosticLifecycleFields {
    UIApplicationState state = UIApplication.sharedApplication.applicationState;
    NSString *stateName = state == UIApplicationStateActive ? @"active" : (state == UIApplicationStateBackground ? @"background" : @"inactive");
    task_vm_info_data_t memoryInfo = {0};
    mach_msg_type_number_t memoryInfoCount = TASK_VM_INFO_COUNT;
    NSMutableDictionary *fields = [@{
        @"application_state":stateName,
        @"system_uptime_seconds":@(NSProcessInfo.processInfo.systemUptime),
        @"app_version":[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"unknown",
        @"app_build":[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"unknown",
        @"ios_version":UIDevice.currentDevice.systemVersion ?: @"unknown"
    } mutableCopy];
    if (RuntimeDiagnostics.shared.enabled && task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&memoryInfo, &memoryInfoCount) == KERN_SUCCESS)
        fields[@"process_phys_footprint_bytes"] = @(memoryInfo.phys_footprint);
    return fields;
}

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    [RuntimeDiagnostics.shared beginAppSessionWithFields:[self diagnosticLifecycleFields]];
    [HostPerfMetrics.shared markLaunchStarted];
    [HostPlaybackNetworkMonitor.shared start];
    [HostMemoryBudgetCoordinator.shared startMonitoring];
    [HostRuntimeLifecycleCoordinator.shared startMonitoring];
    UNUserNotificationCenter.currentNotificationCenter.delegate = self;
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.overrideUserInterfaceStyle=HostSelectedInterfaceStyle();
    self.window.backgroundColor=UIColor.clearColor;
    HostInstallGlassBackdrop(self.window);
    RootViewController *vc = [RootViewController new];
    // 播放占用判定：回放期间运行时空闲回收绝不触发。在 AppDelegate 注册以避免
    // 撑大已逼近模块行数预算的 RootViewController.m。
    __weak RootViewController *weakVC = vc;
    __block _Atomic(BOOL) cachedRootPlaybackActive = false;
    __block _Atomic(BOOL) refreshPending = false;
    [HostRuntimeLifecycleCoordinator.shared registerPlaybackActiveProvider:^BOOL{
        BOOL active = (PlaybackCoordinator.shared.currentSession != nil);
        if (active) return active;
        if (NSThread.isMainThread) {
            RootViewController *w = weakVC;
            active = (w && (w.currentPlayer != nil || w.avPlayer != nil || w.cicadaPlayer != nil || w.remoteAdapter != nil));
            atomic_store(&cachedRootPlaybackActive, active);
            return active;
        }
        BOOL snapshot = atomic_load(&cachedRootPlaybackActive);
        if (!atomic_exchange(&refreshPending, true)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                RootViewController *w = weakVC;
                BOOL next = (w && (w.currentPlayer != nil || w.avPlayer != nil || w.cicadaPlayer != nil || w.remoteAdapter != nil));
                atomic_store(&cachedRootPlaybackActive, next);
                atomic_store(&refreshPending, false);
            });
        }
        return snapshot;
    }];
    UINavigationController *nav = [[HostNavigationController alloc] initWithRootViewController:vc];
    self.window.rootViewController = nav;
    [self.window makeKeyAndVisible];
    [HostPerfMetrics.shared markDidFinishLaunching];
    return YES;
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions options))completionHandler {
    (void)center; (void)notification;
    if (completionHandler) {
        completionHandler(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionSound | UNNotificationPresentationOptionList);
    }
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
didReceiveNotificationResponse:(UNNotificationResponse *)response
         withCompletionHandler:(void (^)(void))completionHandler {
    (void)center;
    NSDictionary *info = response.notification.request.content.userInfo;
    NSString *channelID = [info[@"channelID"] isKindOfClass:NSString.class] ? info[@"channelID"] : nil;
    if (channelID.length) {
        UINavigationController *nav = [self.window.rootViewController isKindOfClass:UINavigationController.class] ? (UINavigationController *)self.window.rootViewController : nil;
        RootViewController *root = [nav.viewControllers.firstObject isKindOfClass:RootViewController.class] ? (RootViewController *)nav.viewControllers.firstObject : nil;
        if (root) {
            NSDictionary *channel = [root channelWithID:channelID];
            if (channel) dispatch_async(dispatch_get_main_queue(), ^{ [root playChannel:channel route:nil]; });
        }
    }
    if (completionHandler) completionHandler();
}

- (void)applicationWillResignActive:(UIApplication *)application {
    [RuntimeDiagnostics.shared recordLifecycleCheckpoint:@"app_will_resign_active" fields:[self diagnosticLifecycleFields]];
}

- (void)applicationDidEnterBackground:(UIApplication *)application {
    [RuntimeDiagnostics.shared recordLifecycleCheckpoint:@"entered_background" fields:[self diagnosticLifecycleFields]];
}

- (void)applicationWillEnterForeground:(UIApplication *)application {
    [RuntimeDiagnostics.shared recordLifecycleCheckpoint:@"entered_foreground" fields:[self diagnosticLifecycleFields]];
}

- (void)applicationDidBecomeActive:(UIApplication *)application {
    [RuntimeDiagnostics.shared recordLifecycleCheckpoint:@"app_became_active" fields:[self diagnosticLifecycleFields]];
}

- (void)applicationDidReceiveMemoryWarning:(UIApplication *)application {
    [HostImageLoader.shared clearCache];
    [MediaMetadataCache.shared evictMemoryCache];
    [XMLTVStore.shared evictMemoryCache];
    [RuntimeDiagnostics.shared recordLifecycleCheckpoint:@"memory_warning_received" fields:[self diagnosticLifecycleFields]];
}

- (void)applicationWillTerminate:(UIApplication *)application {
    [RuntimeDiagnostics.shared endAppSession];
}

@end
