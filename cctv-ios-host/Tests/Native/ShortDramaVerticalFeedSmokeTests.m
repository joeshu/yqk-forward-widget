#import <XCTest/XCTest.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import "ShortDramaVerticalFeedController.h"
#import "PlaybackCoordinator.h"
#import "HostMemoryBudgetCoordinator.h"

// Private cell API: exercise real Auto Layout/layer ownership without a decoder.
@interface ShortDramaFeedCell : UICollectionViewCell
@property(nonatomic, strong) UIView *videoHost;
@property(nonatomic, strong) AVPlayerLayer *attachedLayer;
@property(nonatomic, strong) UILabel *episodeBadge;
@property(nonatomic, strong) UILabel *titleLabel;
@property(nonatomic, strong) UIControl *seekHitArea;
- (void)attachPlayerLayer:(AVPlayerLayer *)layer;
@end
@interface ShortDramaVerticalFeedController (InteractionSmoke)
- (void)teardownFeed;
@end

/// Native runtime smoke test for ShortDramaVerticalFeedController.
/// Directly instantiates and presents the vertical feed in a live UIWindow so
/// unrecognized-selector crashes on viewDidAppear: / updateSlidingPoolAroundIndex:
/// (such as B3 PlaybackCoordinator activateSession: and B4 HostMemoryBudgetCoordinator
/// shortDramaPreloadNeighborBudget) fail CI immediately instead of slipping through
/// as ObjC compiler warnings.
@interface ShortDramaVerticalFeedSmokeTests : XCTestCase
@end

@implementation ShortDramaVerticalFeedSmokeTests

- (void)testFirstPageFitsVideoBetweenControlsWithoutSwiping {
    for (NSNumber *index in @[@0, @2]) {
        for (NSValue *size in @[[NSValue valueWithCGSize:CGSizeMake(390, 844)],
                                [NSValue valueWithCGSize:CGSizeMake(768, 1024)]]) {
            ShortDramaVerticalFeedController *feed = [[ShortDramaVerticalFeedController alloc]
                initWithTitle:@"短剧首屏布局：完整画面和底部进度条适配较长的剧名"
                episodes:@[@{@"name":@"第一集"}, @{@"name":@"第二集"}, @{@"name":@"第三集"}]
                initialIndex:index.integerValue episodeResolver:^ShortDramaResolveCancel(NSInteger i, void (^completion)(NSURL *, NSDictionary *, NSString *)) {
                    // Keep resolution pending: the first visible page must be
                    // laid out and attached even before the URL arrives.
                    return ^{};
                }];
            UIWindow *window = [[UIWindow alloc] initWithFrame:(CGRect){CGPointZero, size.CGSizeValue}];
            window.rootViewController = feed;
            [window makeKeyAndVisible];
            [feed.view layoutIfNeeded];
            [feed viewDidAppear:NO];
            UICollectionView *collection = [feed valueForKey:@"collectionView"];
            [collection layoutIfNeeded];
            ShortDramaFeedCell *cell = (id)[collection cellForItemAtIndexPath:[NSIndexPath indexPathForItem:index.integerValue inSection:0]];
            XCTAssertNotNil(cell);
            XCTAssertEqualWithAccuracy(collection.contentOffset.y, index.integerValue * collection.bounds.size.height, 0.5);
            XCTAssertNotNil(cell.attachedLayer);
            XCTAssertEqual(cell.attachedLayer.superlayer, cell.videoHost.layer);
            XCTAssertGreaterThan(cell.attachedLayer.bounds.size.width, 1.0);
            XCTAssertGreaterThan(cell.attachedLayer.bounds.size.height, 1.0);
            XCTAssertTrue(CGRectEqualToRect(cell.attachedLayer.frame, cell.videoHost.bounds));
            XCTAssertEqualObjects(cell.attachedLayer.videoGravity, AVLayerVideoGravityResizeAspect);

            UIButton *close = [feed valueForKey:@"closeButton"];
            UIButton *gravity = [feed valueForKey:@"gravityButton"];
            UIButton *more = [feed valueForKey:@"rightRailToggleButton"];
            XCTAssertFalse(more.hidden);
            for (NSString *key in @[@"lockButton", @"rateButton", @"favoriteButton", @"shareButton", @"drawerButton"]) {
                UIButton *action = [feed valueForKey:key];
                XCTAssertNotNil(action);
                XCTAssertFalse(action.hidden);
                XCTAssertTrue(CGRectIntersectsRect(feed.view.bounds, [action convertRect:action.bounds toView:feed.view]), @"%@ index=%@ bounds=%@ frame=%@ rail=%@", key, index, NSStringFromCGRect(feed.view.bounds), NSStringFromCGRect([action convertRect:action.bounds toView:feed.view]), NSStringFromCGRect(action.superview.frame));
            }
            CGRect video = [cell.videoHost convertRect:cell.videoHost.bounds toView:feed.view];
            CGRect moreFrame = [more convertRect:more.bounds toView:feed.view];
            XCTAssertLessThanOrEqual(CGRectGetMaxY(close.frame), CGRectGetMinY(video));
            XCTAssertLessThanOrEqual(CGRectGetMaxY(gravity.frame), CGRectGetMinY(video));
            XCTAssertGreaterThan(CGRectGetMinY(moreFrame), CGRectGetMaxY(video));
            XCTAssertGreaterThan(CGRectGetMinY(cell.episodeBadge.frame), CGRectGetMaxY(cell.videoHost.frame));
            XCTAssertGreaterThan(CGRectGetMinY(cell.seekHitArea.frame), CGRectGetMaxY(cell.titleLabel.frame));
            XCTAssertGreaterThanOrEqual(CGRectGetHeight(cell.seekHitArea.frame), 44.0);
            CGRect progress = [cell.seekHitArea convertRect:cell.seekHitArea.bounds toView:feed.view];
            XCTAssertLessThanOrEqual(CGRectGetMaxY(progress), CGRectGetMaxY(feed.view.safeAreaLayoutGuide.layoutFrame));

            [gravity sendActionsForControlEvents:UIControlEventTouchUpInside];
            XCTAssertEqualObjects(cell.attachedLayer.videoGravity, AVLayerVideoGravityResizeAspectFill);
            [gravity sendActionsForControlEvents:UIControlEventTouchUpInside];
            XCTAssertEqualObjects(cell.attachedLayer.videoGravity, AVLayerVideoGravityResizeAspect);
            [feed teardownFeed];
            window.hidden = YES;
        }
    }
}

- (void)testReusedCellCannotDetachOrResizeVisibleCellsLayer {
    ShortDramaFeedCell *oldCell = [[ShortDramaFeedCell alloc] initWithFrame:CGRectMake(0, 0, 390, 844)];
    ShortDramaFeedCell *visibleCell = [[ShortDramaFeedCell alloc] initWithFrame:CGRectMake(0, 0, 768, 1024)];
    AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:[AVPlayer new]];
    [oldCell attachPlayerLayer:layer];
    [visibleCell attachPlayerLayer:layer];
    CGRect visibleFrame = layer.frame;
    [oldCell layoutSubviews];
    XCTAssertTrue(CGRectEqualToRect(layer.frame, visibleFrame));
    [oldCell prepareForReuse];
    XCTAssertEqual(layer.superlayer, visibleCell.videoHost.layer);
    XCTAssertTrue(CGRectEqualToRect(layer.frame, visibleCell.videoHost.bounds));
    // Rebinding the same remembered layer must reclaim it if another cell took it.
    [oldCell attachPlayerLayer:layer];
    [visibleCell attachPlayerLayer:layer];
    XCTAssertEqual(layer.superlayer, visibleCell.videoHost.layer);
    XCTAssertTrue(CGRectEqualToRect(layer.frame, visibleCell.videoHost.bounds));
}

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
