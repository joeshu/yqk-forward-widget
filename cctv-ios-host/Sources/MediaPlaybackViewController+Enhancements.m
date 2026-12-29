#import "MediaPlaybackViewController+Enhancements.h"
#import "HostDLNACastManager.h"
#import "HostGlassActionSheetViewController.h"
#import "HostVODFullscreenDrawerViewController.h"
#import "HostPlaybackStallRecovery.h"
#import "HostPictureInPictureCoordinator.h"
#import "HostPlayerStatsHUDView.h"
#import "MediaPlaybackFullscreenHost.h"
#import "MediaPlaybackCicadaAdapter.h"
#import "MediaPlaybackMPVAdapter.h"
#import "RuntimeDiagnostics.h"
#import <AVKit/AVKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

static const void *kHostStallRecoveryKey = &kHostStallRecoveryKey;
static const void *kHostInlineStatsHUDKey = &kHostInlineStatsHUDKey;
static const void *kHostInlineStatsTimerKey = &kHostInlineStatsTimerKey;
static const void *kHostInlineStatsObserverKey = &kHostInlineStatsObserverKey;
static const void *kHostMutedStateKey = &kHostMutedStateKey;
static const void *kHostLastRemoteProgressReportKey = &kHostLastRemoteProgressReportKey;

@interface CCTVPhotoSaveTrampoline : NSObject
@property(nonatomic, weak) id owner;
- (void)savedImage:(UIImage *)image didFinishSavingWithError:(NSError *)error contextInfo:(void *)contextInfo;
@end
@implementation CCTVPhotoSaveTrampoline
- (void)savedImage:(UIImage *)image didFinishSavingWithError:(NSError *)error contextInfo:(void *)contextInfo {
    __unused id released = contextInfo ? CFBridgingRelease(contextInfo) : nil;
    id owner = self.owner;
    if (!owner) return;
    NSString *msg = error ? @"保存相册失败，请检查相册权限" : @"截图已保存到相册";
    dispatch_async(dispatch_get_main_queue(), ^{
        SEL s = NSSelectorFromString(@"showGestureFeedback:");
        if ([owner respondsToSelector:s]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            [owner performSelector:s withObject:msg];
#pragma clang diagnostic pop
        }
    });
}
@end

static inline id _Nullable EnhGetValue(id obj, NSString *key) {
    if (!obj || !key.length) return nil;
    SEL sel = NSSelectorFromString(key);
    return [obj respondsToSelector:sel] ? [obj valueForKey:key] : nil;
}

static inline void EnhSetValue(id obj, NSString *key, id _Nullable val) {
    if (!obj || !key.length) return;
    NSString *setterName = [NSString stringWithFormat:@"set%@%@:",
                            [key substringToIndex:1].uppercaseString,
                            [key substringFromIndex:1]];
    if ([obj respondsToSelector:NSSelectorFromString(setterName)]) {
        [obj setValue:val forKey:key];
    }
}

@interface MediaPlaybackViewController (EnhancementsPrivateBridge)
- (BOOL)isCicadaEngineActive;
- (NSTimeInterval)activeEngineCurrentPosition;
- (NSTimeInterval)activeEngineDuration;
- (void)seekActiveEngineToTime:(NSTimeInterval)time completion:(nullable void (^)(BOOL finished))completion;
- (void)setActiveEngineRate:(float)rate;
- (void)pauseActiveEngine;
- (void)playActiveEngine;
- (void)resolveAndPlay;
- (void)playResult:(NSDictionary *)result;
- (void)showGestureFeedback:(NSString *)text;
- (void)toggleCicadaFullscreen;
- (void)configureMediaSleepTimerMinutes:(NSInteger)minutes;
@end

@implementation MediaPlaybackViewController (Enhancements)

- (HostPlaybackStallRecovery *)stallRecoveryCoordinator {
    HostPlaybackStallRecovery *coordinator = objc_getAssociatedObject(self, kHostStallRecoveryKey);
    if (!coordinator) {
        coordinator = [HostPlaybackStallRecovery new];
        objc_setAssociatedObject(self, kHostStallRecoveryKey, coordinator, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return coordinator;
}

- (NSArray *)enhancementAlternates {
    id alternates = self.result[@"alternates"];
    return [alternates isKindOfClass:NSArray.class] ? (NSArray *)alternates : @[];
}

- (BOOL)executeStallRecoveryAtPosition:(NSTimeInterval)stalledAt engine:(NSString *)engine {
    NSArray *alternates = [self enhancementAlternates];
    id altVal = EnhGetValue(self, @"selectedAlternateIndex");
    NSInteger selectedAlt = [altVal respondsToSelector:@selector(integerValue)] ? [altVal integerValue] : -1;
    id linesVal = EnhGetValue(self, @"lines");
    NSArray *lines = [linesVal isKindOfClass:NSArray.class] ? linesVal : @[];
    id lineVal = EnhGetValue(self, @"lineIndex");
    NSInteger lineIndex = [lineVal respondsToSelector:@selector(integerValue)] ? [lineVal integerValue] : 0;

    BOOL canStepDownQuality = alternates.count > 1 && (selectedAlt + 1) < (NSInteger)alternates.count;
    BOOL canSwitchLine = lines.count > 1;
    HostPlaybackStallRecovery *coordinator = [self stallRecoveryCoordinator];
    HostStallRecoveryStage stage = [coordinator nextStageCanStepDownQuality:canStepDownQuality canSwitchLine:canSwitchLine];
    NSString *stageName = [coordinator diagnosticNameForStage:stage];
    NSString *traceID = EnhGetValue(self, @"diagnosticTraceID") ?: @"";
    NSString *attemptID = EnhGetValue(self, @"playbackAttemptID") ?: @"";

    [RuntimeDiagnostics.shared recordEvent:@"playback_stall_recovery_started" category:@"playback" fields:@{
        @"player": engine ?: @"unknown",
        @"playback_attempt_id": attemptID,
        @"correlation_id": traceID,
        @"attempt": @(coordinator.attemptsUsed),
        @"stage": stageName,
        @"stalled_position_seconds": @(stalledAt)
    }];

    self.status.text = [coordinator statusTextForStage:stage];
    self.status.accessibilityLabel = self.status.text;

    if (stage == HostStallRecoveryStageSoftReconnect) {
        NSTimeInterval target = MAX(0, stalledAt);
        [self seekActiveEngineToTime:target completion:^(BOOL finished) {
            if (finished) [self playActiveEngine];
        }];
        return YES;
    }

    if (stage == HostStallRecoveryStageFreshResolve) {
        EnhSetValue(self, @"pendingQualitySeekTime", @(MAX(0, stalledAt)));
        EnhSetValue(self, @"pendingQualityWasPlaying", @YES);
        EnhSetValue(self, @"pendingQualityRestorePlaybackState", @YES);
        EnhSetValue(self, @"pendingResolutionReason", @"stall_recovery");
        [self resolveAndPlay];
        return YES;
    }

    if (stage == HostStallRecoveryStageAlternateLine) {
        EnhSetValue(self, @"pendingQualitySeekTime", @(MAX(0, stalledAt)));
        EnhSetValue(self, @"pendingQualityWasPlaying", @YES);
        EnhSetValue(self, @"pendingQualityRestorePlaybackState", @YES);
        EnhSetValue(self, @"pendingResolutionReason", @"stall_recovery");
        if (canStepDownQuality) {
            UIButton *synthetic = [UIButton buttonWithType:UIButtonTypeSystem];
            synthetic.tag = selectedAlt + 1;
            SEL sel = NSSelectorFromString(@"selectAlternate:");
            if ([self respondsToSelector:sel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                [self performSelector:sel withObject:synthetic];
#pragma clang diagnostic pop
                return YES;
            }
        }
        if (canSwitchLine) {
            NSInteger nextLine = (lineIndex + 1) % (NSInteger)lines.count;
            UIButton *synthetic = [UIButton buttonWithType:UIButtonTypeSystem];
            synthetic.tag = nextLine;
            SEL sel = NSSelectorFromString(@"selectLine:");
            if ([self respondsToSelector:sel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                [self performSelector:sel withObject:synthetic];
#pragma clang diagnostic pop
                return YES;
            }
        }
        [self resolveAndPlay];
        return YES;
    }

    return NO;
}

- (NSDictionary<NSString *, id> *)buildEnhancementStatsSnapshot {
    NSMutableDictionary<NSString *, id> *stats = [NSMutableDictionary dictionary];
    id adapter = EnhGetValue(self, @"cicadaAdapter");
    AVPlayer *player = EnhGetValue(self, @"player");
    id bpsVal = EnhGetValue(self, @"cicadaAdapterDownloadBPS");
    double downloadBPS = [bpsVal respondsToSelector:@selector(doubleValue)] ? [bpsVal doubleValue] : 0;
    id stallVal = EnhGetValue(self, @"diagnosticStallCount");
    NSInteger stallCount = [stallVal respondsToSelector:@selector(integerValue)] ? [stallVal integerValue] : 0;

    if (adapter && [adapter respondsToSelector:@selector(playbackStatsSnapshot)]) {
        NSDictionary *raw = [(id)adapter playbackStatsSnapshot];
        if ([raw isKindOfClass:NSDictionary.class]) [stats addEntriesFromDictionary:raw];
    } else if (player.currentItem) {
        stats[@"engine"] = @"AVPlayer";
        AVPlayerItemAccessLogEvent *event = player.currentItem.accessLog.events.lastObject;
        if (event.observedBitrate > 0) stats[@"bitrateMbps"] = @(event.observedBitrate / 1e6);
        if (event.indicatedBitrate > 0 && !stats[@"bitrateMbps"]) stats[@"bitrateMbps"] = @(event.indicatedBitrate / 1e6);
        if (event.numberOfDroppedVideoFrames >= 0) stats[@"droppedFrames"] = @(event.numberOfDroppedVideoFrames);
        CGSize natural = player.currentItem.presentationSize;
        if (natural.width > 0 && natural.height > 0) {
            stats[@"resolution"] = [NSString stringWithFormat:@"%.0fx%.0f", natural.width, natural.height];
        }
        double pos = CMTimeGetSeconds(player.currentTime);
        NSValue *rangeVal = player.currentItem.loadedTimeRanges.firstObject;
        if (rangeVal && isfinite(pos)) {
            CMTimeRange range = rangeVal.CMTimeRangeValue;
            double end = CMTimeGetSeconds(CMTimeRangeGetEnd(range));
            if (isfinite(end)) stats[@"bufferAheadSec"] = @(MAX(0, end - pos));
        }
    }
    if (downloadBPS > 0 && !stats[@"speedBytesPerSec"]) {
        stats[@"speedBytesPerSec"] = @(downloadBPS / 8.0);
    }
    stats[@"stallCount"] = @(stallCount);
    return stats;
}

- (void)installInlineStatsHUDIfNeeded {
    if (!self.isViewLoaded) return;
    HostPlayerStatsHUDView *hud = objc_getAssociatedObject(self, kHostInlineStatsHUDKey);
    UIView *container = EnhGetValue(self, @"videoView") ?: self.view;
    if (!hud) {
        hud = [HostPlayerStatsHUDView new];
        hud.translatesAutoresizingMaskIntoConstraints = NO;
        hud.accessibilityIdentifier = @"media-inline-stats-hud";
        hud.hidden = YES;
        objc_setAssociatedObject(self, kHostInlineStatsHUDKey, hud, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (hud.superview != container) {
        [hud removeFromSuperview];
        [container addSubview:hud];
        [NSLayoutConstraint activateConstraints:@[
            [hud.topAnchor constraintEqualToAnchor:container.topAnchor constant:10.0],
            [hud.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:10.0],
            [hud.trailingAnchor constraintLessThanOrEqualToAnchor:container.trailingAnchor constant:-10.0]
        ]];
    }
    if (![objc_getAssociatedObject(self, kHostInlineStatsObserverKey) boolValue]) {
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refreshInlineStatsHUD) name:MediaPlaybackStatsHUDPreferenceDidChangeNotification object:nil];
        objc_setAssociatedObject(self, kHostInlineStatsObserverKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [self refreshInlineStatsHUD];
}

- (void)refreshInlineStatsHUD {
    if (!NSThread.isMainThread) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf refreshInlineStatsHUD]; });
        return;
    }
    HostPlayerStatsHUDView *hud = objc_getAssociatedObject(self, kHostInlineStatsHUDKey);
    if (!hud) return;
    BOOL enabled = [NSUserDefaults.standardUserDefaults boolForKey:MediaPlaybackStatsHUDPreferenceKey];
    hud.hidden = !enabled;
    NSTimer *timer = objc_getAssociatedObject(self, kHostInlineStatsTimerKey);
    if (!enabled) {
        [timer invalidate];
        objc_setAssociatedObject(self, kHostInlineStatsTimerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    [hud updateWithSnapshot:[self buildEnhancementStatsSnapshot]];
    if (!timer || !timer.valid) {
        __weak typeof(self) weakSelf = self;
        timer = [NSTimer scheduledTimerWithTimeInterval:1.5 repeats:YES block:^(NSTimer *t) {
            MediaPlaybackViewController *owner = weakSelf;
            if (!owner || !owner.view.window) { [t invalidate]; return; }
            HostPlayerStatsHUDView *h = objc_getAssociatedObject(owner, kHostInlineStatsHUDKey);
            if (!h || h.hidden) { [t invalidate]; return; }
            [h updateWithSnapshot:[owner buildEnhancementStatsSnapshot]];
        }];
        objc_setAssociatedObject(self, kHostInlineStatsTimerKey, timer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static const void *kHostPreviewGenKey = &kHostPreviewGenKey;
static const void *kHostPreviewAssetKey = &kHostPreviewAssetKey;
static const void *kHostPreviewSeqKey = &kHostPreviewSeqKey;

- (void)teardownEnhancements {
    NSTimer *timer = objc_getAssociatedObject(self, kHostInlineStatsTimerKey);
    [timer invalidate];
    objc_setAssociatedObject(self, kHostInlineStatsTimerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    AVAssetImageGenerator *gen = objc_getAssociatedObject(self, kHostPreviewGenKey);
    [gen cancelAllCGImageGeneration];
    objc_setAssociatedObject(self, kHostPreviewGenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, kHostPreviewAssetKey, nil, OBJC_ASSOCIATION_ASSIGN);
}

- (void)toggleInlineStatsHUD {
    BOOL next = ![NSUserDefaults.standardUserDefaults boolForKey:MediaPlaybackStatsHUDPreferenceKey];
    [NSUserDefaults.standardUserDefaults setBool:next forKey:MediaPlaybackStatsHUDPreferenceKey];
    [NSNotificationCenter.defaultCenter postNotificationName:MediaPlaybackStatsHUDPreferenceDidChangeNotification object:nil];
}

- (void)setMuteEnabledForEnhancements:(BOOL)muted {
    objc_setAssociatedObject(self, kHostMutedStateKey, @(muted), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    AVPlayer *player = EnhGetValue(self, @"player");
    player.muted = muted;
    id adapter = EnhGetValue(self, @"cicadaAdapter");
    if ([adapter respondsToSelector:@selector(setMuted:)]) {
        [adapter setMuted:muted];
    }
    if ([self respondsToSelector:@selector(showGestureFeedback:)]) {
        [self showGestureFeedback:muted ? @"已静音" : @"已取消静音"];
    }
}

- (void)adjustPlaybackRateByDelta:(double)delta {
    double current = [NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaPlaybackRate"]
        ? [NSUserDefaults.standardUserDefaults doubleForKey:@"cctv.mediaPlaybackRate"] : 1.0;
    double next = MAX(0.5, MIN(3.0, current + delta));
    [NSUserDefaults.standardUserDefaults setDouble:next forKey:@"cctv.mediaPlaybackRate"];
    [self setActiveEngineRate:(float)next];
    if ([self respondsToSelector:@selector(showGestureFeedback:)]) {
        [self showGestureFeedback:[NSString stringWithFormat:@"倍速 %.2gx", next]];
    }
}

#pragma mark - Keyboard Shortcuts

- (BOOL)canBecomeFirstResponder {
    return YES;
}

- (NSArray<UIKeyCommand *> *)keyCommands {
    NSMutableArray<UIKeyCommand *> *cmds = [NSMutableArray arrayWithObjects:
        [UIKeyCommand commandWithTitle:@"播放/暂停" image:nil action:@selector(enhKeyTogglePlayPause) input:@" " modifierFlags:0 propertyList:nil],
        [UIKeyCommand commandWithTitle:@"快退 10 秒" image:nil action:@selector(enhKeySeekBack) input:UIKeyInputLeftArrow modifierFlags:0 propertyList:nil],
        [UIKeyCommand commandWithTitle:@"快进 10 秒" image:nil action:@selector(enhKeySeekForward) input:UIKeyInputRightArrow modifierFlags:0 propertyList:nil],
        [UIKeyCommand commandWithTitle:@"全屏切换" image:nil action:@selector(enhKeyToggleFullscreen) input:@"f" modifierFlags:0 propertyList:nil],
        [UIKeyCommand commandWithTitle:@"静音切换" image:nil action:@selector(enhKeyToggleMute) input:@"m" modifierFlags:0 propertyList:nil],
        [UIKeyCommand commandWithTitle:@"减速" image:nil action:@selector(enhKeyRateDown) input:@"[" modifierFlags:0 propertyList:nil],
        [UIKeyCommand commandWithTitle:@"加速" image:nil action:@selector(enhKeyRateUp) input:@"]" modifierFlags:0 propertyList:nil],
        [UIKeyCommand commandWithTitle:@"统计面板" image:nil action:@selector(toggleInlineStatsHUD) input:@"i" modifierFlags:0 propertyList:nil],
        nil];
    for (int d = 0; d <= 9; d++) {
        NSString *digit = [NSString stringWithFormat:@"%d", d];
        [cmds addObject:[UIKeyCommand commandWithTitle:[NSString stringWithFormat:@"跳转 %d0%%", d]
                                                 image:nil
                                                action:@selector(enhKeySeekDigit:)
                                                 input:digit
                                         modifierFlags:0
                                          propertyList:digit]];
    }
    return cmds;
}

- (void)enhKeyTogglePlayPause {
    BOOL playing = NO;
    if ([self isCicadaEngineActive]) {
        MediaPlaybackCicadaAdapter *adapter = EnhGetValue(self, @"cicadaAdapter");
        playing = (adapter.state == MediaPlaybackCicadaAdapterStatePlaying);
    } else {
        AVPlayer *player = EnhGetValue(self, @"player");
        playing = (player.timeControlStatus == AVPlayerTimeControlStatusPlaying);
    }
    if (playing) [self pauseActiveEngine];
    else [self playActiveEngine];
}

- (void)enhKeySeekBack {
    NSTimeInterval cur = [self activeEngineCurrentPosition];
    if (isfinite(cur)) [self seekActiveEngineToTime:MAX(0, cur - 10.0) completion:nil];
}

- (void)enhKeySeekForward {
    NSTimeInterval cur = [self activeEngineCurrentPosition];
    NSTimeInterval dur = [self activeEngineDuration];
    if (isfinite(cur)) {
        NSTimeInterval target = (isfinite(dur) && dur > 0) ? MIN(dur, cur + 10.0) : (cur + 10.0);
        [self seekActiveEngineToTime:target completion:nil];
    }
}

- (void)enhKeyToggleFullscreen {
    if ([self isCicadaEngineActive] && [self respondsToSelector:@selector(toggleCicadaFullscreen)]) {
        [self toggleCicadaFullscreen];
    }
}

- (void)enhKeyToggleMute {
    BOOL muted = [objc_getAssociatedObject(self, kHostMutedStateKey) boolValue];
    [self setMuteEnabledForEnhancements:!muted];
}

- (void)enhKeyRateDown { [self adjustPlaybackRateByDelta:-0.25]; }
- (void)enhKeyRateUp { [self adjustPlaybackRateByDelta:0.25]; }

- (void)enhKeySeekDigit:(UIKeyCommand *)command {
    NSTimeInterval dur = [self activeEngineDuration];
    if (!isfinite(dur) || dur <= 0) return;
    NSInteger digit = [command.input integerValue];
    [self seekActiveEngineToTime:dur * (digit / 10.0) completion:nil];
}

- (void)configureFullscreenHostEnhancements:(MediaPlaybackFullscreenHost *)host {
    if (!host) return;
    __weak typeof(self) weakSelf = self;
    __weak MediaPlaybackFullscreenHost *weakHost = host;
    host.onRequestStatsSnapshot = ^NSDictionary<NSString *, id> * {
        return [weakSelf buildEnhancementStatsSnapshot] ?: @{};
    };
    host.onLockChanged = ^(BOOL locked) {
        MediaPlaybackViewController *o = weakSelf;
        if (o) EnhSetValue(o, @"gestureLockActive", @(locked));
    };
    host.onScaleFillChanged = ^(BOOL fillVideo) {
        MediaPlaybackViewController *o = weakSelf;
        if (!o) return;
        NSString *gravity = fillVideo ? AVLayerVideoGravityResizeAspectFill : AVLayerVideoGravityResizeAspect;
        id adapter = EnhGetValue(o, @"cicadaAdapter");
        if ([adapter respondsToSelector:@selector(applyVideoGravity:)]) [adapter applyVideoGravity:gravity];
    };
    host.onScrubPreviewSeekTo = ^(NSTimeInterval targetTime) {
        MediaPlaybackViewController *o = weakSelf;
        if (!o) return;
        id adapter = EnhGetValue(o, @"cicadaAdapter");
        if ([adapter isKindOfClass:MediaPlaybackMPVAdapter.class]) {
            [(MediaPlaybackMPVAdapter *)adapter seekToTime:targetTime exact:NO completion:nil];
        }
    };
    host.onRequestPreviewImageAtTime = ^(NSTimeInterval targetTime, void (^completion)(UIImage * _Nullable)) {
        MediaPlaybackViewController *o = weakSelf;
        if (!o || !completion) return;
        AVPlayer *player = EnhGetValue(o, @"player");
        AVAsset *asset = player.currentItem.asset;
        if (!asset) { completion(nil); return; }
        AVAssetImageGenerator *gen = objc_getAssociatedObject(o, kHostPreviewGenKey);
        if (!gen || gen.asset != asset) {
            [gen cancelAllCGImageGeneration];
            gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
            gen.appliesPreferredTrackTransform = YES;
            gen.maximumSize = CGSizeMake(320, 180);
            gen.requestedTimeToleranceBefore = CMTimeMakeWithSeconds(2.0, 600);
            gen.requestedTimeToleranceAfter = CMTimeMakeWithSeconds(2.0, 600);
            objc_setAssociatedObject(o, kHostPreviewAssetKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(o, kHostPreviewGenKey, gen, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        } else {
            [gen cancelAllCGImageGeneration];
        }
        NSUInteger seq = [objc_getAssociatedObject(o, kHostPreviewSeqKey) unsignedIntegerValue] + 1;
        objc_setAssociatedObject(o, kHostPreviewSeqKey, @(seq), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CMTime cmTime = CMTimeMakeWithSeconds(MAX(0, targetTime), 600);
        [gen generateCGImagesAsynchronouslyForTimes:@[[NSValue valueWithCMTime:cmTime]] completionHandler:^(CMTime rt, CGImageRef img, CMTime at, AVAssetImageGeneratorResult result, NSError *err) {
            if (result == AVAssetImageGeneratorCancelled) return;
            UIImage *uiImg = (result == AVAssetImageGeneratorSucceeded && img) ? [UIImage imageWithCGImage:img] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                MediaPlaybackViewController *owner = weakSelf;
                if (!owner || [objc_getAssociatedObject(owner, kHostPreviewSeqKey) unsignedIntegerValue] != seq) return;
                completion(uiImg);
            });
        }];
    };
    host.onToggleMute = ^{
        MediaPlaybackViewController *o = weakSelf;
        if (!o) return;
        BOOL muted = [objc_getAssociatedObject(o, kHostMutedStateKey) boolValue];
        [o setMuteEnabledForEnhancements:!muted];
    };
    host.onAdjustRateBy = ^(double delta) {
        [weakSelf adjustPlaybackRateByDelta:delta];
    };
    host.onOpenDLNACast = ^{
        MediaPlaybackViewController *o = weakSelf;
        MediaPlaybackFullscreenHost *h = weakHost;
        if (!o || !h) return;
        NSString *urlStr = [o.result[@"url"] isKindOfClass:NSString.class] ? o.result[@"url"] : nil;
        NSURL *url = urlStr.length ? [NSURL URLWithString:urlStr] : nil;
        NSString *title = [o.result[@"title"] isKindOfClass:NSString.class] ? o.result[@"title"] : (o.title ?: @"当前视频");
        [HostDLNACastManager presentPickerFrom:h mediaURL:url title:title];
    };
    host.onOpenDrawer = ^{
        MediaPlaybackViewController *o = weakSelf;
        MediaPlaybackFullscreenHost *h = weakHost;
        if (!o || !h) return;
        [HostVODFullscreenDrawerViewController presentFrom:h configure:^(HostVODFullscreenDrawerViewController *drawer) {
            id eps = EnhGetValue(o, @"episodes");
            if ([eps isKindOfClass:NSArray.class]) drawer.episodes = eps;
            drawer.selectedEpisodeIndex = [EnhGetValue(o, @"episodeIndex") integerValue];
            id lines = EnhGetValue(o, @"lines");
            if ([lines isKindOfClass:NSArray.class]) drawer.lines = lines;
            drawer.selectedLineIndex = [EnhGetValue(o, @"lineIndex") integerValue];
            id alts = o.result[@"alternates"];
            if ([alts isKindOfClass:NSArray.class]) drawer.qualities = alts;
            drawer.selectedQualityIndex = [EnhGetValue(o, @"selectedAlternateIndex") integerValue];
            id adapter = EnhGetValue(o, @"cicadaAdapter");
            if ([adapter isKindOfClass:MediaPlaybackMPVAdapter.class]) {
                drawer.chapters = [(MediaPlaybackMPVAdapter *)adapter availableChapters];
            }
            drawer.statsHUDEnabled = [NSUserDefaults.standardUserDefaults boolForKey:MediaPlaybackStatsHUDPreferenceKey];
            drawer.onSelectEpisode = ^(NSInteger idx) {
                MediaPlaybackViewController *owner = weakSelf;
                if (!owner) return;
                [owner selectEpisodeAtIndex:idx];
            };
            drawer.onSelectLine = ^(NSInteger idx) {
                MediaPlaybackViewController *owner = weakSelf;
                if (!owner) return;
                UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem]; b.tag = idx;
                SEL s = NSSelectorFromString(@"selectLine:");
                if ([owner respondsToSelector:s]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                    [owner performSelector:s withObject:b];
#pragma clang diagnostic pop
                }
            };
            drawer.onSelectQuality = ^(NSInteger idx) {
                MediaPlaybackViewController *owner = weakSelf;
                if (!owner) return;
                UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem]; b.tag = idx;
                SEL s = NSSelectorFromString(@"selectAlternate:");
                if ([owner respondsToSelector:s]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                    [owner performSelector:s withObject:b];
#pragma clang diagnostic pop
                }
            };
            drawer.onSelectChapter = ^(NSInteger idx) {
                MediaPlaybackViewController *owner = weakSelf;
                if (!owner) return;
                id ad = EnhGetValue(owner, @"cicadaAdapter");
                if ([ad isKindOfClass:MediaPlaybackMPVAdapter.class]) [(MediaPlaybackMPVAdapter *)ad selectChapterAtIndex:idx];
            };
            drawer.onSelectRate = ^(double rate) {
                [NSUserDefaults.standardUserDefaults setDouble:rate forKey:@"cctv.mediaPlaybackRate"];
                [weakSelf setActiveEngineRate:(float)rate];
            };
            drawer.onToggleStatsHUD = ^(BOOL enabled) {
                [NSUserDefaults.standardUserDefaults setBool:enabled forKey:MediaPlaybackStatsHUDPreferenceKey];
                [NSNotificationCenter.defaultCenter postNotificationName:MediaPlaybackStatsHUDPreferenceDidChangeNotification object:nil];
            };
            drawer.onOpenDLNACast = h.onOpenDLNACast;
            drawer.onCaptureScreenshot = ^{
                MediaPlaybackViewController *owner = weakSelf;
                MediaPlaybackFullscreenHost *hh = weakHost;
                if (!owner || !hh) return;
                [owner captureAndPresentScreenshotFromViewController:hh];
            };
            drawer.onToggleABLoop = ^{
                MediaPlaybackViewController *owner = weakSelf;
                if (!owner) return;
                id ad = EnhGetValue(owner, @"cicadaAdapter");
                if (![ad isKindOfClass:MediaPlaybackMPVAdapter.class]) {
                    [owner showGestureFeedback:@"当前播放引擎暂不支持 A-B 复读"];
                    return;
                }
                MediaPlaybackMPVAdapter *mpv = (MediaPlaybackMPVAdapter *)ad;
                if (mpv.abLoopA < 0) {
                    [mpv setABLoopA:mpv.currentPosition];
                    [owner showGestureFeedback:@"已设复读起点 A"];
                } else if (mpv.abLoopB < 0) {
                    if (mpv.currentPosition <= mpv.abLoopA) {
                        [owner showGestureFeedback:@"终点 B 需大于起点 A"];
                        return;
                    }
                    [mpv setABLoopB:mpv.currentPosition];
                    [owner showGestureFeedback:@"已开启 A-B 复读"];
                } else {
                    [mpv clearABLoop];
                    [owner showGestureFeedback:@"已清除 A-B 复读"];
                }
            };
            drawer.onSelectSleepMinutes = ^(NSInteger minutes) {
                MediaPlaybackViewController *owner = weakSelf;
                if (owner) [owner configureMediaSleepTimerMinutes:minutes];
            };
        }];
    };
}

- (void)reportRemotePlaybackProgress:(NSTimeInterval)position duration:(NSTimeInterval)duration paused:(BOOL)paused completed:(BOOL)completed {
    if (!self.context || [self.context[@"localMedia"] boolValue]) return;
    NSDictionary *source = [self.context[@"source"] isKindOfClass:NSDictionary.class] ? self.context[@"source"] : nil;
    NSInteger port = [source[@"port"] respondsToSelector:@selector(integerValue)] ? [source[@"port"] integerValue] : 0;
    if (port <= 0 || port > 65535) return;
    NSTimeInterval now = CACurrentMediaTime();
    if (!completed && !paused) {
        NSNumber *lastTs = objc_getAssociatedObject(self, kHostLastRemoteProgressReportKey);
        if (lastTs && (now - lastTs.doubleValue) < 10.0) return;
    }
    id rawID = nil;
    id eps = EnhGetValue(self, @"episodes");
    NSInteger epIdx = [EnhGetValue(self, @"episodeIndex") integerValue];
    if ([eps isKindOfClass:NSArray.class] && epIdx >= 0 && epIdx < (NSInteger)[(NSArray *)eps count]) {
        id ep = [(NSArray *)eps objectAtIndex:(NSUInteger)epIdx];
        if ([ep isKindOfClass:NSDictionary.class]) rawID = ep[@"id"];
    }
    if (!rawID && [self.context[@"item"] isKindOfClass:NSDictionary.class]) rawID = self.context[@"item"][@"id"];
    if (!rawID && [self.context[@"detail"] isKindOfClass:NSDictionary.class]) rawID = self.context[@"detail"][@"id"];
    NSString *itemID = rawID ? [rawID description] : @"";
    if (!itemID.length) return;
    NSDictionary *payload = @{
        @"itemId": itemID,
        @"position": @(isfinite(position) ? MAX(0, position) : 0),
        @"duration": @(isfinite(duration) ? MAX(0, duration) : 0),
        @"paused": @(paused),
        @"completed": @(completed)
    };
    NSData *body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!body) return;
    objc_setAssociatedObject(self, kHostLastRemoteProgressReportKey, @(now), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%ld/api/v1/progress", (long)port]];
    if (!url) return;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:3.0];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = body;
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(__unused NSData *d, __unused NSURLResponse *r, __unused NSError *e) {}] resume];
}

- (BOOL)presentFullscreenAutoNextCountdownIfPossibleWithConfirm:(dispatch_block_t)onConfirm {
    MediaPlaybackFullscreenHost *host = EnhGetValue(self, @"cicadaFullscreenHost");
    if (!host || !host.presentingViewController || !onConfirm) return NO;
    id eps = EnhGetValue(self, @"episodes");
    NSInteger idx = [EnhGetValue(self, @"episodeIndex") integerValue];
    if (![eps isKindOfClass:NSArray.class] || idx + 1 >= (NSInteger)[(NSArray *)eps count]) return NO;
    id nextObj = [(NSArray *)eps objectAtIndex:(NSUInteger)(idx + 1)];
    NSDictionary *nextEp = [nextObj isKindOfClass:NSDictionary.class] ? nextObj : nil;
    NSString *nextTitle = [nextEp[@"name"] isKindOfClass:NSString.class] ? nextEp[@"name"] : [NSString stringWithFormat:@"第 %ld 集", (long)(idx + 2)];
    [host showAutoNextCountdownWithTitle:nextTitle seconds:5 onConfirm:onConfirm onCancel:nil];
    return YES;
}

- (void)handleMPVPictureInPictureFailureNotification:(NSNotification *)notification {
    if (![notification.userInfo[@"failed"] boolValue]) return;
    id adapter = EnhGetValue(self, @"cicadaAdapter");
    if ([adapter isKindOfClass:MediaPlaybackMPVAdapter.class] && [HostPictureInPictureCoordinator resultSupportsAVPlayerForPiP:self.result]) {
        double pos = [(MediaPlaybackMPVAdapter *)adapter currentPosition];
        if (isfinite(pos) && pos > 0) EnhSetValue(self, @"pendingQualitySeekTime", @(pos));
        [HostPictureInPictureCoordinator markPendingPiPAfterSwitchForOwner:self];
        NSMutableDictionary *av = [self.result mutableCopy] ?: [NSMutableDictionary dictionary];
        av[@"playbackEngine"] = @"avplayer";
        av[@"requiresWebPlayback"] = @NO;
        av[@"parse"] = @0;
        av[@"jx"] = @0;
        self.status.text = @"正在切换系统播放器以开启画中画…";
        [self playResult:av.copy];
        return;
    }
    [self showGestureFeedback:@"当前视频暂不支持画中画"];
}

- (void)enh_savedScreenshot:(UIImage *)image didFinishSavingWithError:(NSError *)error contextInfo:(void *)contextInfo {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (error) {
            [self showGestureFeedback:@"保存相册失败，请检查相册权限"];
        } else {
            [self showGestureFeedback:@"截图已保存到相册"];
        }
    });
}

- (void)captureActivePlaybackScreenshotWithCompletion:(void (^)(UIImage * _Nullable image, NSError * _Nullable error))completion {
    if (!completion) return;
    id ad = EnhGetValue(self, @"cicadaAdapter");
    if ([ad isKindOfClass:MediaPlaybackMPVAdapter.class]) {
        [(MediaPlaybackMPVAdapter *)ad captureScreenshotWithCompletion:completion];
        return;
    }
    AVPlayer *player = EnhGetValue(self, @"player");
    AVPlayerItem *item = player.currentItem;
    if (!item) {
        completion(nil, [NSError errorWithDomain:@"CCTVHostScreenshot" code:-1001 userInfo:@{NSLocalizedDescriptionKey: @"当前播放引擎暂不支持截图"}]);
        return;
    }
    AVPlayerItemVideoOutput *videoOutput = nil;
    for (AVPlayerItemOutput *out in item.outputs) {
        if ([out isKindOfClass:AVPlayerItemVideoOutput.class]) {
            videoOutput = (AVPlayerItemVideoOutput *)out;
            break;
        }
    }
    BOOL newlyAttached = NO;
    if (!videoOutput) {
        videoOutput = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:@{
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)
        }];
        [item addOutput:videoOutput];
        newlyAttached = YES;
    }
    __block void (^readPixelBufferAndFallback)(BOOL) = nil;
    readPixelBufferAndFallback = ^(BOOL allowRetryTick) {
        CMTime currentTime = [item currentTime];
        if (CMTIME_IS_NUMERIC(currentTime)) {
            CVPixelBufferRef pixelBuffer = [videoOutput copyPixelBufferForItemTime:currentTime itemTimeForDisplay:NULL];
            if (pixelBuffer) {
                UIImage *img = nil;
                if (CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
                    void *baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer);
                    size_t bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer);
                    size_t width = CVPixelBufferGetWidth(pixelBuffer);
                    size_t height = CVPixelBufferGetHeight(pixelBuffer);
                    if (baseAddress && width > 0 && height > 0) {
                        CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
                        CGContextRef cgCtx = CGBitmapContextCreate(baseAddress, width, height, 8, bytesPerRow, colorSpace, kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
                        if (cgCtx) {
                            CGImageRef cgImage = CGBitmapContextCreateImage(cgCtx);
                            if (cgImage) {
                                img = [UIImage imageWithCGImage:cgImage];
                                CGImageRelease(cgImage);
                            }
                            CGContextRelease(cgCtx);
                        }
                        CGColorSpaceRelease(colorSpace);
                    }
                    CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
                }
                CVPixelBufferRelease(pixelBuffer);
                if (img) {
                    readPixelBufferAndFallback = nil;
                    completion(img, nil);
                    return;
                }
            }
        }
        if (allowRetryTick) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (readPixelBufferAndFallback) {
                    readPixelBufferAndFallback(NO);
                    readPixelBufferAndFallback = nil;
                }
            });
            return;
        }
        readPixelBufferAndFallback = nil;
        AVAsset *asset = item.asset;
        if (!asset) {
            completion(nil, [NSError errorWithDomain:@"CCTVHostScreenshot" code:-1002 userInfo:@{NSLocalizedDescriptionKey: @"当前画面暂不可截取，请稍候重试"}]);
            return;
        }
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.requestedTimeToleranceBefore = CMTimeMakeWithSeconds(1.0, 600);
        gen.requestedTimeToleranceAfter = CMTimeMakeWithSeconds(1.0, 600);
        CMTime target = CMTIME_IS_NUMERIC(currentTime) ? currentTime : kCMTimeZero;
        __weak typeof(self) weakSelf = self;
        [gen generateCGImagesAsynchronouslyForTimes:@[[NSValue valueWithCMTime:target]] completionHandler:^(CMTime rt, CGImageRef imgRef, CMTime at, AVAssetImageGeneratorResult result, NSError *err) {
            UIImage *uiImg = (result == AVAssetImageGeneratorSucceeded && imgRef) ? [UIImage imageWithCGImage:imgRef] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                UIImage *finalImg = uiImg;
                if (!finalImg) {
                    UIView *container = EnhGetValue(weakSelf, @"videoView");
                    if ([container isKindOfClass:UIView.class] && !container.hidden && CGRectGetWidth(container.bounds) > 10) {
                        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithBounds:container.bounds];
                        finalImg = [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *ctx) {
                            [container drawViewHierarchyInRect:container.bounds afterScreenUpdates:NO];
                        }];
                    }
                }
                if (finalImg) {
                    completion(finalImg, nil);
                } else {
                    completion(nil, [NSError errorWithDomain:@"CCTVHostScreenshot" code:-1003 userInfo:@{NSLocalizedDescriptionKey: @"当前画面暂不可截取，请稍候重试"}]);
                }
            });
        }];
    };
    readPixelBufferAndFallback(newlyAttached);
}

- (void)captureAndPresentScreenshotFromViewController:(UIViewController *)presenter {
    if (!presenter) return;
    __weak typeof(self) weakSelf = self;
    __weak UIViewController *weakPresenter = presenter;
    [self captureActivePlaybackScreenshotWithCompletion:^(UIImage *img, NSError *err) {
        MediaPlaybackViewController *owner = weakSelf;
        UIViewController *vc = weakPresenter;
        if (!owner || !vc) return;
        if (!img) {
            [owner showGestureFeedback:err.localizedDescription ?: @"截图失败"];
            return;
        }
        HostGlassSheetAction *saveAction = [HostGlassSheetAction actionWithTitle:@"保存到相册" subtitle:@"将当前画面写入系统相册" value:nil icon:@"square.and.arrow.down" tint:nil destructive:NO selected:NO handler:^{
            CCTVPhotoSaveTrampoline *trampoline = [CCTVPhotoSaveTrampoline new];
            trampoline.owner = weakSelf;
            void *retained = (void *)CFBridgingRetain(trampoline);
            UIImageWriteToSavedPhotosAlbum(img, trampoline, @selector(savedImage:didFinishSavingWithError:contextInfo:), retained);
        }];
        HostGlassSheetAction *shareAction = [HostGlassSheetAction actionWithTitle:@"分享截图" subtitle:@"通过系统分享面板发送或隔空投送" value:nil icon:@"square.and.arrow.up" tint:nil destructive:NO selected:NO handler:^{
            UIActivityViewController *av = [[UIActivityViewController alloc] initWithActivityItems:@[img] applicationActivities:nil];
            av.popoverPresentationController.sourceView = vc.view;
            av.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(vc.view.bounds), CGRectGetMidY(vc.view.bounds), 1, 1);
            [vc presentViewController:av animated:YES completion:nil];
        }];
        [HostGlassActionSheetViewController presentOn:vc title:@"截图成功" subtitle:nil badgeText:nil badgeColor:nil sections:@[[HostGlassSheetSection sectionWithTitle:nil actions:@[saveAction, shareAction]]] sourceView:vc.view];
    }];
}

@end
