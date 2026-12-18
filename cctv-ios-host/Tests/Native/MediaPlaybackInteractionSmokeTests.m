#import <XCTest/XCTest.h>
#import "MediaPlaybackAVSession.h"

@interface ResumeBufferFixture : NSObject
@property(nonatomic) CMTime currentTime;
@property(nonatomic) BOOL playbackBufferEmpty;
@property(nonatomic,copy) NSArray<NSValue *> *loadedTimeRanges;
@end
@implementation ResumeBufferFixture
- (BOOL)isPlaybackBufferEmpty {return self.playbackBufferEmpty;}
@end
#import "MediaPlaybackCicadaControls.h"
#import "MediaPlaybackFullscreenHost.h"
#import "PlaybackOverlayController.h"
#import "MediaAdaptationMonitor.h"

@interface TrackingSeekSlider : UISlider
@property(nonatomic) BOOL simulatedTracking;
@end
@implementation TrackingSeekSlider
- (BOOL)isTracking { return self.simulatedTracking; }
@end

@interface MediaPlaybackInteractionSmokeTests : XCTestCase
@end

@implementation MediaPlaybackInteractionSmokeTests
- (void)testResumeNeedsContinuousBufferAtSelectedRate {
    ResumeBufferFixture *fixture=[ResumeBufferFixture new];
    AVPlayerItem *item=(id)fixture;
    fixture.currentTime=CMTimeMake(10,1);
    fixture.loadedTimeRanges=@[
        [NSValue valueWithCMTimeRange:CMTimeRangeMake(CMTimeMake(9,1),CMTimeMake(3,1))],
        [NSValue valueWithCMTimeRange:CMTimeRangeMake(CMTimeMake(13,1),CMTimeMake(30,1))]
    ];
    XCTAssertTrue(MediaPlaybackHasWarmBuffer(item,1));
    XCTAssertFalse(MediaPlaybackHasWarmBuffer(item,2));
    fixture.currentTime=CMTimeMake(25,2);
    XCTAssertFalse(MediaPlaybackHasWarmBuffer(item,1));
    fixture.currentTime=CMTimeMake(13,1);
    XCTAssertTrue(MediaPlaybackHasWarmBuffer(item,2));
    fixture.playbackBufferEmpty=YES;
    XCTAssertFalse(MediaPlaybackHasWarmBuffer(item,1));
    XCTAssertEqualWithAccuracy(CMTimeGetSeconds(MediaPlaybackHistoryTolerance()),0.35,0.001);
}

- (void)testLiveOverlayTimeoutTapAndRearm {
    PlaybackOverlayController *policy = [PlaybackOverlayController new];
    policy.voiceOverRunningProvider = ^BOOL{return NO;};
    XCTAssertEqualWithAccuracy(policy.autoHideInterval, 3, 0.01);
    policy.autoHideInterval = 15;
    [policy show];
    NSTimer *initial = [policy valueForKey:@"timer"];
    XCTAssertEqualWithAccuracy(initial.fireDate.timeIntervalSinceNow, 15, 1);
    [policy rearmAutoHide];
    XCTAssertFalse(initial.valid);
    [[policy valueForKey:@"timer"] fire];
    XCTAssertFalse(policy.visible);
    [policy toggle];
    XCTAssertTrue(policy.visible);
    NSTimer *again = [policy valueForKey:@"timer"];
    XCTAssertEqualWithAccuracy(again.fireDate.timeIntervalSinceNow, 15, 1);
    [policy invalidate];
}
- (void)testFullscreenPreservesAspectUntilExplicitFill {
    MediaPlaybackFullscreenHost *host = [MediaPlaybackFullscreenHost new];
    host.view.frame = CGRectMake(0, 0, 384, 800);
    UIView *surface = [UIView new];
    [host attachAspectFitRenderView:surface aspectRatio:16.0 / 9.0];
    [host viewDidLayoutSubviews];
    XCTAssertEqualWithAccuracy(surface.frame.size.height, 216, 0.5);
    XCTAssertEqualWithAccuracy(CGRectGetMidY(surface.frame), 400, 0.5);
    UIButton *scale = [host valueForKey:@"scaleButton"];
    XCTAssertNotNil(scale);
    [scale sendActionsForControlEvents:UIControlEventTouchUpInside];
    [host viewDidLayoutSubviews];
    XCTAssertEqualWithAccuracy(surface.frame.size.height, 800, 0.5);
    XCTAssertEqualWithAccuracy(surface.frame.size.width, 800 * 16.0 / 9.0, 0.5);
    XCTAssertEqualWithAccuracy(CGRectGetMidX(surface.frame), 192, 0.5);
    [scale sendActionsForControlEvents:UIControlEventTouchUpInside];
    [host viewDidLayoutSubviews];
    XCTAssertEqualWithAccuracy(surface.frame.size.height, 216, 0.5);
    [host updateAspectFitRenderViewAspectRatio:9.0 / 16.0];
    [host viewDidLayoutSubviews];
    XCTAssertEqualWithAccuracy(surface.frame.size.height, 384 * 16.0 / 9.0, 0.5);
}

- (void)ignoreControlAction {}
- (MediaPlaybackCicadaControls *)controlsInView:(UIView *)view {
    return [[MediaPlaybackCicadaControls alloc] initWithVideoView:view target:self
        playPauseAction:@selector(ignoreControlAction) rewindAction:@selector(ignoreControlAction) forwardAction:@selector(ignoreControlAction) fullscreenAction:@selector(ignoreControlAction)
        beginScrubAction:@selector(ignoreControlAction) changeScrubAction:@selector(ignoreControlAction) endScrubAction:@selector(ignoreControlAction) cancelScrubAction:@selector(ignoreControlAction)];
}

- (void)testSliderRemainsHittableInlineFullscreenAndAfterReparenting {
    UIView *inlineView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 390, 260)];
    MediaPlaybackCicadaControls *controls = [self controlsInView:inlineView];
    MediaPlaybackFullscreenHost *host = [MediaPlaybackFullscreenHost new];
    [host loadViewIfNeeded];
    // Check compact portrait, landscape, and a second entry, including restore.
    for (NSValue *size in @[[NSValue valueWithCGSize:CGSizeMake(390, 844)],
                            [NSValue valueWithCGSize:CGSizeMake(844, 390)]]) {
        host.view.frame = (CGRect){CGPointZero, size.CGSizeValue};
        for (NSNumber *fullscreen in @[@NO, @YES, @NO, @YES]) {
            if (fullscreen.boolValue) [host attachControls:controls];
            else [host detachControlsToContainer:inlineView];
            UIView *container = fullscreen.boolValue ? host.view : inlineView;
            controls.view.hidden = NO;
            [container layoutIfNeeded];
            UISlider *slider = controls.seekSlider;
            XCTAssertGreaterThanOrEqual(slider.bounds.size.height, 44.0);
            XCTAssertGreaterThan(slider.bounds.size.width, 100.0);
            for (NSNumber *ratio in @[@0.2, @0.5, @0.8]) {
                CGPoint point = CGPointMake(slider.bounds.size.width * ratio.doubleValue, CGRectGetMidY(slider.bounds));
                UIView *hit = [container hitTest:[slider convertPoint:point toView:container] withEvent:nil];
                XCTAssertTrue(hit == slider || [hit isDescendantOfView:slider], @"The visible timeline must receive touches across its track");
            }
        }
    }
}

- (void)testFullscreenDoesNotAutoHideDuringSliderTracking {
    MediaPlaybackFullscreenHost *host = [MediaPlaybackFullscreenHost new];
    [host loadViewIfNeeded];
    MediaPlaybackCicadaControls *controls = [self controlsInView:[UIView new]];
    [host attachControls:controls];
    TrackingSeekSlider *slider = [TrackingSeekSlider new];
    [controls setValue:slider forKey:@"seekSlider"];
    [host updatePlayingState:YES enabled:YES];
    PlaybackOverlayController *overlay = [host valueForKey:@"overlayController"];
    slider.simulatedTracking = YES;
    XCTAssertFalse(overlay.canAutoHide(), @"A drag lasting over the hide timeout must keep its controls");
    slider.simulatedTracking = NO;
    if (!UIAccessibilityIsVoiceOverRunning()) XCTAssertTrue(overlay.canAutoHide());
}

- (void)testProtocolRecognitionDoesNotInventNetworkLatency {
    XCTestExpectation *done = [self expectationWithDescription:@"CENC protocol inspection"];
    [MediaAdaptationMonitor.shared probeURLString:@"cenc://fixture-episode" headers:nil contextTag:@"smoke" completion:^(NSDictionary *report) {
        XCTAssertEqualObjects(report[@"networkMeasured"], @NO);
        XCTAssertNil(report[@"elapsedMs"], @"Recognizing a protocol does not measure a connection");
        XCTAssertNil(report[@"status"], @"No HTTP request means no observed HTTP 200");
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:1.0];
}
@end
