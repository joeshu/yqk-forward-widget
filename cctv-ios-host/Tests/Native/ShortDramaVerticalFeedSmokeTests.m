#import <XCTest/XCTest.h>
#import <UIKit/UIKit.h>
#import "ShortDramaVerticalFeedController.h"
#import "PlaybackCoordinator.h"
#import "HostMemoryBudgetCoordinator.h"

/// Native runtime smoke test for ShortDramaVerticalFeedController.
/// Directly instantiates and presents the vertical feed in a live UIWindow so
/// unrecognized-selector crashes on viewDidAppear: / updateSlidingPoolAroundIndex:
/// (such as B3 PlaybackCoordinator activateSession: and B4 HostMemoryBudgetCoordinator
/// shortDramaPreloadNeighborBudget) fail CI immediately instead of slipping through
/// as ObjC compiler warnings.
@interface ShortDramaVerticalFeedSmokeTests : XCTestCase
@end

@implementation ShortDramaVerticalFeedSmokeTests

- (void)testOpenFeedAcquiresSessionAndExercisesSlidingPoolWithoutCrash {
    NSArray<NSDictionary *> *episodes = @[
        @{@"name": @"第 1 集", @"url": @"https://example.invalid/ep1.m3u8"},
        @{@"name": @"第 2 集", @"url": @"https://example.invalid/ep2.m3u8"},
        @{@"name": @"第 3 集", @"url": @"https://example.invalid/ep3.m3u8"}
    ];

    ShortDramaVerticalFeedController *feed = [[ShortDramaVerticalFeedController alloc]
        initWithTitle:@"短剧冒烟测试"
             episodes:episodes
         initialIndex:0
      episodeResolver:nil];

    UIWindow *window = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 390, 844)];
    window.rootViewController = feed;
    [window makeKeyAndVisible];

    [feed loadViewIfNeeded];
    [feed.view layoutIfNeeded];
    // Exercises B3 (PlaybackCoordinator.acquireSession:) and B4 (HostMemoryBudgetCoordinator.currentPressure).
    XCTAssertNoThrow([feed viewDidAppear:NO]);

    // Pump main runloop so direct-URL applyURL dispatch_async settles.
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.15]];

    id<PlaybackSession> session = [PlaybackCoordinator shared].currentSession;
    XCTAssertEqual(session, (id<PlaybackSession>)feed, @"ShortDrama feed must acquire PlaybackCoordinator session on viewDidAppear");
    XCTAssertTrue([session respondsToSelector:@selector(sessionHasContent)]);
    XCTAssertTrue([session respondsToSelector:@selector(sessionIsPlaying)]);
    XCTAssertTrue([session sessionHasContent]);

    // Exercise remote controls & episode stepping through PlaybackCoordinator.
    XCTAssertEqual([[PlaybackCoordinator shared] play], MPRemoteCommandHandlerStatusSuccess);
    XCTAssertEqual([[PlaybackCoordinator shared] step:1], MPRemoteCommandHandlerStatusSuccess);
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.10]];

    // Clean teardown must release session.
    [feed dismissViewControllerAnimated:NO completion:nil];
    if ([feed respondsToSelector:NSSelectorFromString(@"teardownFeed")]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        [feed performSelector:NSSelectorFromString(@"teardownFeed")];
#pragma clang diagnostic pop
    }
    XCTAssertNil([PlaybackCoordinator shared].currentSession);
    window.hidden = YES;
}

- (void)testLateResolverCallbackDroppedAndFailedSlotRetriesOnReenter {
    __block NSMutableDictionary<NSNumber *, void (^)(NSURL *, NSDictionary *, NSString *)> *pending = [NSMutableDictionary dictionary];
    __block NSInteger resolveCallsForEp0 = 0;

    ShortDramaEpisodeResolver resolver = ^ShortDramaResolveCancel(NSInteger index, void (^completion)(NSURL * _Nullable, NSDictionary<NSString *, NSString *> * _Nullable, NSString * _Nullable)) {
        if (index == 0) resolveCallsForEp0 += 1;
        pending[@(index)] = [completion copy];
        return ^{};
    };

    NSArray<NSDictionary *> *episodes = @[
        @{@"name": @"第 1 集"},
        @{@"name": @"第 2 集"}
    ];
    ShortDramaVerticalFeedController *feed = [[ShortDramaVerticalFeedController alloc]
        initWithTitle:@"失败重试与迟回调冒烟"
             episodes:episodes
         initialIndex:0
      episodeResolver:resolver];

    UIWindow *window = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 390, 844)];
    window.rootViewController = feed;
    [window makeKeyAndVisible];
    [feed loadViewIfNeeded];
    [feed viewDidAppear:NO];

    XCTAssertEqual(resolveCallsForEp0, 1);
    void (^ep0Completion)(NSURL *, NSDictionary *, NSString *) = pending[@0];
    XCTAssertNotNil(ep0Completion);

    // 1. Fail ep0, then invoke a stale late callback — must NOT resurrect ep0.
    ep0Completion(nil, nil, @"模拟解析失败");
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    ep0Completion([NSURL URLWithString:@"https://example.invalid/stale.m3u8"], nil, nil);
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    XCTAssertFalse([(id<PlaybackSession>)feed sessionHasContent], @"Late callback after Failed state must be dropped");

    // 2. Step to ep1 and back to ep0 — Failed slot must auto-retry on re-enter as current.
    XCTAssertEqual([[PlaybackCoordinator shared] step:1], MPRemoteCommandHandlerStatusSuccess);
    XCTAssertEqual([[PlaybackCoordinator shared] step:-1], MPRemoteCommandHandlerStatusSuccess);
    XCTAssertEqual(resolveCallsForEp0, 2, @"Re-entering failed episode as current must trigger auto-retry");

    if ([feed respondsToSelector:NSSelectorFromString(@"teardownFeed")]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        [feed performSelector:NSSelectorFromString(@"teardownFeed")];
#pragma clang diagnostic pop
    }
    window.hidden = YES;
}

@end
