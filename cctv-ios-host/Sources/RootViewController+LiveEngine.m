#import "RootViewController_Internal.h"
#import "RootViewController+CatalogModernUI.h"
#import "CCTVLiveControlSheetViewController.h"
#import "HostDLNACastManager.h"
#import "HostLiveOverlayDrawerViewController.h"
#import "HostPlayerStatsHUDView.h"
#import "HostToastHUD.h"
#import "LocalMediaStore.h"
#import <MediaPlayer/MediaPlayer.h>
#import <objc/runtime.h>

static const void *kLiveStatsHUDKey = &kLiveStatsHUDKey;
static const void *kLiveStatsTimerKey = &kLiveStatsTimerKey;
static const void *kLiveDVRPathKey = &kLiveDVRPathKey;
static const void *kLiveGestureLockKey = &kLiveGestureLockKey;
static const void *kLiveVolumeViewKey = &kLiveVolumeViewKey;
static const void *kLivePanStartVolKey = &kLivePanStartVolKey;
static const void *kLivePanHandledKey = &kLivePanHandledKey;
static const void *kLiveGesturesInstalledKey = &kLiveGesturesInstalledKey;
static const void *kLiveFailedChannelTimesKey = &kLiveFailedChannelTimesKey;
static const void *kLiveZapSnapshotViewKey = &kLiveZapSnapshotViewKey;

@interface RootViewController (LiveEngineWave3Internal)
- (NSDictionary<NSString *, id> *)liveStatsSnapshot;
- (void)showLiveFeedbackPill:(NSString *)text;
- (void)installLiveStatsHUDIfNeeded;
- (void)installLiveGestureEnhancementsIfNeeded;
- (void)refreshLiveStatsHUD;
- (void)toggleLiveStatsHUD;
- (void)toggleLiveDVRRecording:(BOOL)start;
- (void)zapLiveChannelByOffset:(NSInteger)offset;
- (void)presentLiveDLNACastPicker;
- (NSDictionary *)channelOverrideForChannelID:(NSString *)channelID;
- (NSMutableDictionary<NSString *, NSNumber *> *)liveFailedChannelTimestamps;
- (void)recordLiveChannelFailureForID:(nullable NSString *)channelID;
- (void)clearLiveChannelFailureForID:(nullable NSString *)channelID;
- (BOOL)isRecentlyFailedLiveChannelID:(nullable NSString *)channelID;
- (void)captureLiveZapSnapshotIfPossible;
- (void)dismissLiveZapSnapshotAnimated:(BOOL)animated;
@end

@implementation RootViewController (LiveEngine)

- (void)cicadaAdapterDidShowFirstFrame:(id)adapter {
    if(adapter!=self.remoteAdapter)return;self.firstRender=YES;self.remotePlaybackFailed=NO;[[self liveOverlayPolicy] show];self.firstFrameSeconds=CACurrentMediaTime()-self.playStartedAt;
    [RuntimeDiagnostics.shared recordEvent:@"playback_first_frame_ready" category:@"playback" fields:@{@"player":([adapter isKindOfClass:MediaPlaybackMPVAdapter.class]?@"MPV":@"CicadaPlayer"),@"playback_attempt_id":self.currentRemotePlaybackAttemptID?:@"",@"correlation_id":self.currentPlaybackTraceID?:@"",@"elapsed_ms":@(MAX(0,self.firstFrameSeconds*1000))}];
    self.liveBufferBegan=0;
    self.liveBufferTotal=0;
    if(self.liveRecoveryBegan>0 && [self.liveRecoveryTrace isEqual:self.currentPlaybackTraceID]){
        [RuntimeDiagnostics.shared recordEvent:@"live_transport_recovered" category:@"playback" fields:@{
            @"playback_attempt_id":self.currentRemotePlaybackAttemptID?:@"",
            @"transport":[NSURL URLWithString:self.currentRemoteURL].scheme?:@"unknown",
            @"recovery_ms":@((CACurrentMediaTime()-self.liveRecoveryBegan)*1000),
            @"retry":@(self.remoteRetryCount)}];
    }
    self.liveRecoveryBegan=0;
    if([adapter isKindOfClass:MediaPlaybackMPVAdapter.class] && self.channelID.length){
        if(!self.channelTelemetryStore)self.channelTelemetryStore=[NSMutableDictionary dictionary];
        self.channelTelemetryStore[self.channelID]=@{@"ok":@YES,@"firstFrameMs":@(self.firstFrameSeconds*1000),
            @"probeURL":self.currentRemoteURL?:@"",@"ts":@(NSDate.date.timeIntervalSince1970)};
        [self reloadActiveCatalogView];
    }
    [self.spinner stopAnimating];if(self.remoteCatchupActive){self.titleLabel.text=[NSString stringWithFormat:@"%@ · 回看",self.channelName?:@"频道"];self.titleLabel.hidden=NO;self.infoLabel.text=self.activeCatchupProgramTitle.length?[NSString stringWithFormat:@"回看中 · %@（点更多可返回直播）",self.activeCatchupProgramTitle]:@"回看中 · 点更多可返回直播";self.infoLabel.hidden=NO;HostStyleVideoOverlayGlassContainerWithTint(self.infoLabel,kHostRadiusChip,[UIColor.systemOrangeColor colorWithAlphaComponent:0.32]);self.playerTopScrim.hidden=NO;}else{HostClearVideoOverlayGlassContainer(self.infoLabel);self.infoLabel.hidden=YES;self.titleLabel.text=self.channelName;}
    NSDictionary *overrideDict=[self channelOverrideForChannelID:self.channelID];
    NSString *liveGravity=[overrideDict[@"aspect"] isKindOfClass:NSString.class]?overrideDict[@"aspect"]:([NSUserDefaults.standardUserDefaults stringForKey:@"cctv.mediaVideoGravity"]?:AVLayerVideoGravityResizeAspect);
    if([adapter respondsToSelector:@selector(applyVideoGravity:)])[adapter applyVideoGravity:liveGravity];
    [self installLiveStatsHUDIfNeeded];
    [self installLiveGestureEnhancementsIfNeeded];
    [self clearLiveChannelFailureForID:self.channelID];
    [self dismissLiveZapSnapshotAnimated:YES];
    [self recordStartupStage:@"frame"];[self endPlaybackPriority];[self updateNowPlaying];[self startLiveQualityBadgeTimer];
}
- (void)cicadaAdapter:(id)adapter didUpdateLoading:(BOOL)loading progress:(float)progress {
    if(adapter!=self.remoteAdapter||!self.firstRender)return;
    if(!self.remotePlaybackWanted||self.livePlaybackSuspendedForNavigation||UIApplication.sharedApplication.applicationState!=UIApplicationStateActive){
        self.liveBufferBegan=0;
        return;
    }
    CFTimeInterval now=CACurrentMediaTime();
    if(loading){
        if(!self.liveBufferBegan){
            self.liveBufferBegan=now;
            NSUInteger gen=self.playbackGeneration;
            __weak typeof(self) weakSelf=self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(18*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
                RootViewController *owner=weakSelf;
                if(!owner||owner.playbackGeneration!=gen||owner.remoteAdapter!=adapter||!owner.remotePlaybackWanted||owner.livePlaybackSuspendedForNavigation)return;
                if(owner.liveBufferBegan>0&&(CACurrentMediaTime()-owner.liveBufferBegan)>=17.5){
                    [RuntimeDiagnostics.shared recordEvent:@"live_freeze_watchdog_triggered" category:@"playback" fields:@{@"playback_attempt_id":owner.currentRemotePlaybackAttemptID?:@"",@"channel_id":owner.channelID?:@""}];
                    [owner cicadaAdapter:adapter didFailWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:@{NSLocalizedDescriptionKey:@"直播缓冲超时，正在自动重连"}]];
                }
            });
        }
        return;
    }
    if(!self.liveBufferBegan)return;
    double wait=now-self.liveBufferBegan;
    self.liveBufferBegan=0;
    if(wait<0.25)return;
    self.liveStallCount++;
    self.liveBufferTotal+=wait;
    [HostPerfMetrics.shared recordPlaybackStallDuration:wait engine:([adapter isKindOfClass:MediaPlaybackMPVAdapter.class]?@"mpv":@"cicada")];
    double elapsed=MAX(self.liveBufferTotal,now-self.playStartedAt-self.firstFrameSeconds);
    [RuntimeDiagnostics.shared recordEvent:@"live_transport_rebuffered" category:@"playback" fields:@{
        @"playback_attempt_id":self.currentRemotePlaybackAttemptID?:@"",
        @"stall_ms":@(wait*1000), @"stall_count":@(self.liveStallCount),
        @"stall_wall_ratio":@(self.liveBufferTotal/elapsed)}];
}
- (void)cicadaAdapter:(id)adapter didUpdateVideoSize:(CGSize)size rotation:(NSInteger)rotation {
    (void)rotation;
    if(adapter!=self.remoteAdapter || size.width<=0 || size.height<=0)return;
    self.liveVideoSize=size;
    [self updateLiveQualityBadge];
}
- (void)cicadaAdapter:(id)adapter didUpdateDownloadSpeed:(double)bitsPerSecond {
    if(adapter!=self.remoteAdapter || bitsPerSecond<=0)return;
    self.liveBitrateBps=bitsPerSecond;
    self.livePeakBitrateBps=MAX(self.livePeakBitrateBps,bitsPerSecond);
}
- (void)cicadaAdapter:(id)adapter didFailWithError:(NSError *)error {
    if(adapter!=self.remoteAdapter)return;
    if(!self.remoteCatchupActive)[self recordLiveChannelFailureForID:self.channelID];
    [self dismissLiveZapSnapshotAnimated:NO];
    BOOL reconnect=self.remotePlaybackWanted && [adapter isKindOfClass:MediaPlaybackMPVAdapter.class];
    if(reconnect && (!self.liveRecoveryBegan||![self.liveRecoveryTrace isEqual:self.currentPlaybackTraceID])){
        self.liveRecoveryBegan=CACurrentMediaTime();
        self.liveRecoveryTrace=self.currentPlaybackTraceID;
    }
    if(reconnect && self.firstRender && CACurrentMediaTime()-self.playStartedAt-self.firstFrameSeconds>30)self.remoteRetryCount=0;
    [RuntimeDiagnostics.shared recordEvent:@"playback_failed" category:@"playback" fields:@{@"player":([adapter isKindOfClass:MediaPlaybackMPVAdapter.class]?@"MPV":@"CicadaPlayer"),@"playback_attempt_id":self.currentRemotePlaybackAttemptID?:@"",@"error_domain":error.domain?:@"",@"error_code":@(error.code)}];
    [self recordLiveEngineFailure:adapter];
    self.remotePlaybackFailed=YES;self.remotePlaybackWanted=NO;[self.spinner stopAnimating];
    self.titleLabel.hidden=NO;self.titleLabel.text=self.remoteCatchupActive?@"回看源加载失败 · 可重试或返回直播":@"播放失败 · 可重试或切换线路";HostClearVideoOverlayGlassContainer(self.infoLabel);self.infoLabel.hidden=NO;self.infoLabel.text=error.localizedDescription;if(self.remoteCatchupActive)HostStyleVideoOverlayGlassContainerWithTint(self.infoLabel,kHostRadiusChip,[UIColor.systemOrangeColor colorWithAlphaComponent:0.32]);self.playPauseBtn.enabled=YES;[self.playPauseBtn setTitle:@"重试" forState:UIControlStateNormal];
    self.remoteAdapter.delegate=nil;[self.remoteAdapter destroy];self.remoteAdapter=nil;[self setLiveOverlayHidden:NO];[self endPlaybackPriority];
    if(reconnect && !self.firstRender && self.remoteRetryCount>=1 && !self.remoteCatchupActive){
        NSDictionary *backup=[self nextUntriedAlternateChannel];
        if(backup){[self startRemoteChannel:backup];return;}
    }
    if(reconnect && self.remoteRetryCount<2 && self.currentRemoteURL.length){
        NSUInteger generation=self.playbackGeneration;
        NSString *url=self.currentRemoteURL;
        self.remoteRetryCount++;
        self.remoteFailureRecoveryPending=YES;
        self.remotePlaybackWanted=YES;
        self.titleLabel.text=[NSString stringWithFormat:@"正在重连 · %lu/2",(unsigned long)self.remoteRetryCount];
        __weak typeof(self) weakSelf=self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)((self.remoteRetryCount==1?0.6:1.8)*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
            RootViewController *owner=weakSelf;
            if(!owner || owner.playbackGeneration!=generation || !owner.remoteFailureRecoveryPending ||
               !owner.remotePlaybackWanted || owner.livePlaybackSuspendedForNavigation || ![owner.currentRemoteURL isEqual:url])return;
            owner.remoteFailureRecoveryPending=NO;
            [owner startRemoteChannel:@{@"id":owner.channelID?:url,@"name":owner.channelName?:@"直播",
                @"remoteURL":url,@"headers":owner.currentRemoteHeaders?:@{},
                @"nativePlainRoute":@(owner.nativePlainRouteActive),@"catchupReplay":@(owner.remoteCatchupActive)}];
        });
        return;
    }
    if([adapter isKindOfClass:MediaPlaybackMPVAdapter.class] && !reconnect)return;
    if(self.remoteRetryCount==0&&CCTVRemotePlaybackErrorCanRetrySameURL(error)){self.remoteRetryCount++;[self startRemoteChannel:@{@"id":self.channelID?:@"",@"name":self.channelName?:@"直播",@"remoteURL":self.currentRemoteURL?:@"",@"headers":self.currentRemoteHeaders?:@{},@"nativePlainRoute":@(self.nativePlainRouteActive),@"catchupReplay":@(self.remoteCatchupActive)}];return;}
    NSDictionary *alternate=self.remoteCatchupActive?[self nextUntriedAlternateCatchupChannel]:[self nextUntriedAlternateChannel];
    if(alternate)[self startRemoteChannel:alternate];
}
- (void)cicadaAdapterDidComplete:(id)adapter {if(adapter!=self.remoteAdapter)return;
    if([adapter isKindOfClass:MediaPlaybackMPVAdapter.class] && self.remotePlaybackWanted && !self.remoteCatchupActive){
        [self cicadaAdapter:adapter didFailWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNetworkConnectionLost userInfo:nil]];
        return;
    }
    self.remotePlaybackWanted=NO;[self.playPauseBtn setTitle:@"重播" forState:UIControlStateNormal];self.titleLabel.hidden=NO;HostClearVideoOverlayGlassContainer(self.infoLabel);self.infoLabel.hidden=NO;self.infoLabel.text=self.remoteCatchupActive?@"本段回看已播完 · 可重播或点更多返回实时直播":@"播放已结束 · 可重新连接";if(self.remoteCatchupActive)HostStyleVideoOverlayGlassContainerWithTint(self.infoLabel,kHostRadiusChip,[UIColor.systemOrangeColor colorWithAlphaComponent:0.32]);[self setLiveOverlayHidden:NO];[self updateNowPlaying];}

- (BOOL)startRemoteCicada:(NSString *)address generation:(NSUInteger)generation {
    if(generation!=self.playbackGeneration||self.remoteTriedCicada||![MediaPlaybackCicadaAdapter isAvailable])return NO;
    [self stopPlayback];self.remoteTriedCicada=YES;self.remotePlaybackWanted=YES;
    NSURL *cicadaURL=[NSURL URLWithString:address];NSDictionary *cicadaHeaders=self.nativePlainRouteActive?@{@"User-Agent":@"qqlive",@"Referer":@"https://live.cctv.cn/"}:(self.currentRemoteHeaders?:@{});if([@[@"127.0.0.1",@"localhost",@"::1"] containsObject:(cicadaURL.host.lowercaseString?:@"")]){NSString *tok=PyHostControlToken();if(tok.length){NSMutableDictionary *m=[cicadaHeaders mutableCopy];m[@"X-CCTVHost-Token"]=tok;cicadaHeaders=m.copy;}}
    MediaPlaybackCicadaAdapter *adapter=[[MediaPlaybackCicadaAdapter alloc] initWithURL:cicadaURL headers:cicadaHeaders networkTimeout:12];
    adapter.liveStreamHint=!self.remoteCatchupActive;self.remoteAdapter=adapter;adapter.delegate=self;adapter.playerView.frame=self.playerBox.bounds;adapter.playerView.autoresizingMask=UIViewAutoresizingFlexibleWidth|UIViewAutoresizingFlexibleHeight;[self.playerBox insertSubview:adapter.playerView atIndex:0];
    [adapter prepare];[adapter start];[self updateLiveScreenAwakeState];return YES;
}
- (void)applyLiveProbeToDescriptor:(NSMutableDictionary *)descriptor url:(NSString *)url {
    NSDictionary *telemetry=self.channelID.length?self.channelTelemetryStore[self.channelID]:nil;
    NSTimeInterval probeAge=NSDate.date.timeIntervalSince1970-[telemetry[@"ts"] doubleValue];
    if(![telemetry[@"probeURL"] isEqual:url]||probeAge<0||probeAge>60)telemetry=nil;
    if([telemetry[@"contentType"] isKindOfClass:NSString.class]&&[telemetry[@"contentType"] length])descriptor[@"probedMIME"]=telemetry[@"contentType"];
    if([telemetry[@"headerBytes"] isKindOfClass:NSData.class]){
        descriptor[@"headerBytes"]=telemetry[@"headerBytes"];
        NSString *actual=MediaPlaybackSniffContainerFormat(telemetry[@"headerBytes"]);
        if(actual.length)descriptor[@"probedContainer"]=actual;
    }
}

#pragma mark - Wave 3 Live Enhancements

- (NSDictionary *)channelOverrideForChannelID:(NSString *)channelID {
    if(!channelID.length)return @{};
    NSDictionary *all=[NSUserDefaults.standardUserDefaults dictionaryForKey:@"cctv.channelOverrides.v1"];
    id entry=all[channelID];
    return [entry isKindOfClass:NSDictionary.class]?entry:@{};
}

- (NSDictionary<NSString *, id> *)liveStatsSnapshot {
    NSMutableDictionary<NSString *, id> *stats=[NSMutableDictionary dictionary];
    id adapter=self.remoteAdapter;
    if(adapter&&[adapter respondsToSelector:@selector(playbackStatsSnapshot)]){
        NSDictionary *snap=[adapter playbackStatsSnapshot];
        if([snap isKindOfClass:NSDictionary.class])[stats addEntriesFromDictionary:snap];
    } else if(adapter&&[adapter respondsToSelector:@selector(playbackStatistics)]){
        NSDictionary *snap=[adapter playbackStatistics];
        if([snap isKindOfClass:NSDictionary.class])[stats addEntriesFromDictionary:snap];
    }
    if(self.liveBitrateBps>0&&!stats[@"bitrateMbps"])stats[@"bitrateMbps"]=@(self.liveBitrateBps/1e6);
    if(self.liveVideoSize.width>0&&self.liveVideoSize.height>0&&!stats[@"resolution"]){
        stats[@"resolution"]=[NSString stringWithFormat:@"%.0fx%.0f",self.liveVideoSize.width,self.liveVideoSize.height];
    }
    stats[@"stallCount"]=@(self.liveStallCount);
    return stats;
}

- (void)installLiveStatsHUDIfNeeded {
    if(!self.playerBox)return;
    HostPlayerStatsHUDView *hud=objc_getAssociatedObject(self, kLiveStatsHUDKey);
    if(!hud){
        hud=[HostPlayerStatsHUDView new];
        hud.translatesAutoresizingMaskIntoConstraints=NO;
        hud.accessibilityIdentifier=@"live-stats-hud";
        hud.hidden=YES;
        objc_setAssociatedObject(self, kLiveStatsHUDKey, hud, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if(hud.superview!=self.playerBox){
        [hud removeFromSuperview];
        [self.playerBox addSubview:hud];
        [NSLayoutConstraint activateConstraints:@[
            [hud.topAnchor constraintEqualToAnchor:self.playerBox.safeAreaLayoutGuide.topAnchor constant:12.0],
            [hud.leadingAnchor constraintEqualToAnchor:self.playerBox.safeAreaLayoutGuide.leadingAnchor constant:12.0],
            [hud.trailingAnchor constraintLessThanOrEqualToAnchor:self.playerBox.safeAreaLayoutGuide.trailingAnchor constant:-12.0]
        ]];
    }
    [self refreshLiveStatsHUD];
}

- (void)refreshLiveStatsHUD {
    HostPlayerStatsHUDView *hud=objc_getAssociatedObject(self, kLiveStatsHUDKey);
    if(!hud)return;
    BOOL enabled=[NSUserDefaults.standardUserDefaults boolForKey:@"cctv.mediaStatsHUDEnabled.v1"];
    hud.hidden=!enabled;
    NSTimer *timer=objc_getAssociatedObject(self, kLiveStatsTimerKey);
    if(!enabled){
        [timer invalidate];
        objc_setAssociatedObject(self, kLiveStatsTimerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    [hud updateWithSnapshot:[self liveStatsSnapshot]];
    if(!timer||!timer.valid){
        __weak typeof(self) weakSelf=self;
        timer=[NSTimer scheduledTimerWithTimeInterval:1.5 repeats:YES block:^(NSTimer *t){
            RootViewController *owner=weakSelf;
            if(!owner||!owner.playerBox.window){[t invalidate];return;}
            HostPlayerStatsHUDView *h=objc_getAssociatedObject(owner, kLiveStatsHUDKey);
            if(!h||h.hidden){[t invalidate];return;}
            [h updateWithSnapshot:[owner liveStatsSnapshot]];
        }];
        objc_setAssociatedObject(self, kLiveStatsTimerKey, timer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

- (void)toggleLiveStatsHUD {
    BOOL next=![NSUserDefaults.standardUserDefaults boolForKey:@"cctv.mediaStatsHUDEnabled.v1"];
    [NSUserDefaults.standardUserDefaults setBool:next forKey:@"cctv.mediaStatsHUDEnabled.v1"];
    [self installLiveStatsHUDIfNeeded];
    [self showLiveFeedbackPill:next?@"统计面板已开启":@"统计面板已隐藏"];
}

- (void)toggleLiveDVRRecording:(BOOL)start {
    MediaPlaybackMPVAdapter *mpv=[self.remoteAdapter isKindOfClass:MediaPlaybackMPVAdapter.class]?(MediaPlaybackMPVAdapter *)self.remoteAdapter:nil;
    if(start){
        if(!mpv){[self showLiveFeedbackPill:@"当前解码引擎不支持直播录制"];return;}
        NSString *docs=NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject?:NSTemporaryDirectory();
        NSString *safeName=[[self.channelName?:@"live" componentsSeparatedByCharactersInSet:NSCharacterSet.alphanumericCharacterSet.invertedSet] componentsJoinedByString:@"_"];
        NSString *fileName=[NSString stringWithFormat:@"DVR_%@_%ld.ts",safeName.length?safeName:@"live",(long)NSDate.date.timeIntervalSince1970];
        NSString *path=[docs stringByAppendingPathComponent:fileName];
        if([mpv startRecordingToPath:path]){
            objc_setAssociatedObject(self, kLiveDVRPathKey, path, OBJC_ASSOCIATION_COPY_NONATOMIC);
            [self showLiveFeedbackPill:@"正在录制直播 (DVR)..."];
        } else {
            [self showLiveFeedbackPill:@"启动直播录制失败"];
        }
        return;
    }
    NSString *path=objc_getAssociatedObject(self, kLiveDVRPathKey);
    if(mpv)[mpv stopRecording];
    objc_setAssociatedObject(self, kLiveDVRPathKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
    if(path.length&&[NSFileManager.defaultManager fileExistsAtPath:path]){
        [LocalMediaStore.shared importURLs:@[[NSURL fileURLWithPath:path]] completion:^(NSArray<NSURL *> *imported, NSArray<NSDictionary<NSString *, NSString *> *> *failures){
            (void)failures;
            dispatch_async(dispatch_get_main_queue(),^{
                [self showLiveFeedbackPill:imported.count?@"录制已保存到本地媒体库":@"录制文件保存失败"];
            });
        }];
    } else {
        [self showLiveFeedbackPill:@"直播录制已停止"];
    }
}

- (void)presentLiveDLNACastPicker {
    NSURL *url=self.currentRemoteURL.length?[NSURL URLWithString:self.currentRemoteURL]:nil;
    [HostDLNACastManager presentPickerFrom:self mediaURL:url title:self.channelName?:@"直播频道"];
}

- (void)configureLiveControlSheetEnhancements:(CCTVLiveControlSheetViewController *)sheet {
    if (!sheet) return;
    __weak typeof(self) weakSelf = self;
    sheet.onOpenOverlayDrawer = ^{ [weakSelf presentLiveOverlayDrawer]; };
}

- (void)presentLiveOverlayDrawer {
    __weak typeof(self) weakSelf=self;
    [HostLiveOverlayDrawerViewController presentFrom:self configure:^(HostLiveOverlayDrawerViewController *drawer){
        RootViewController *o=weakSelf;
        if(!o)return;
        drawer.channels=o.allChannels?:@[];
        drawer.currentChannelID=o.channelID;
        drawer.currentChannelName=o.channelName;
        drawer.recordingActive=(objc_getAssociatedObject(o, kLiveDVRPathKey)!=nil);
        drawer.statsHUDEnabled=[NSUserDefaults.standardUserDefaults boolForKey:@"cctv.mediaStatsHUDEnabled.v1"];
        drawer.timeshiftOffset=o.timeshiftController.behindLiveSeconds;
        drawer.timeshiftDuration=o.timeshiftController.seekEnd>o.timeshiftController.seekStart?(o.timeshiftController.seekEnd-o.timeshiftController.seekStart):0;
        drawer.onSelectChannel=^(NSDictionary *ch){[weakSelf playChannel:ch route:nil];};
        drawer.onJumpChannelNumber=^(NSInteger number){
            RootViewController *owner=weakSelf;if(!owner)return;
            NSArray<NSDictionary *> *list=owner.allChannels?:@[];
            NSInteger idx=number-1;
            if(idx>=0&&idx<(NSInteger)list.count)[owner playChannel:list[(NSUInteger)idx] route:nil];
            else [owner showLiveFeedbackPill:[NSString stringWithFormat:@"未找到 %ld 号频道",(long)number]];
        };
        drawer.onSeekTimeshift=^(NSTimeInterval offset){
            RootViewController *owner=weakSelf;if(!owner||!owner.timeshiftController)return;
            NSTimeInterval now=NSDate.date.timeIntervalSince1970;
            NSTimeInterval start=MAX(0,now-offset);
            [owner.timeshiftController requestSeekToStart:start end:now channelID:owner.channelID?:@"" completion:^(__unused BOOL ok, __unused NSError *err){}];
        };
        drawer.onToggleRecording=^(BOOL start){[weakSelf toggleLiveDVRRecording:start];};
        drawer.onToggleStatsHUD=^(__unused BOOL enabled){[weakSelf toggleLiveStatsHUD];};
        drawer.onOpenDLNACast=^{[weakSelf presentLiveDLNACastPicker];};
        drawer.onCaptureScreenshot=^{[weakSelf captureLivePlaybackScreenshot];};
    }];
}

- (NSMutableDictionary<NSString *, NSNumber *> *)liveFailedChannelTimestamps {
    NSMutableDictionary<NSString *, NSNumber *> *dict=objc_getAssociatedObject(self, kLiveFailedChannelTimesKey);
    if(!dict){
        dict=[NSMutableDictionary dictionary];
        objc_setAssociatedObject(self, kLiveFailedChannelTimesKey, dict, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return dict;
}

- (void)recordLiveChannelFailureForID:(nullable NSString *)channelID {
    if(!channelID.length)return;
    [self liveFailedChannelTimestamps][channelID]=@(CACurrentMediaTime());
}

- (void)clearLiveChannelFailureForID:(nullable NSString *)channelID {
    if(!channelID.length)return;
    [[self liveFailedChannelTimestamps] removeObjectForKey:channelID];
}

- (BOOL)isRecentlyFailedLiveChannelID:(nullable NSString *)channelID {
    if(!channelID.length)return NO;
    NSNumber *ts=[self liveFailedChannelTimestamps][channelID];
    if(!ts)return NO;
    if(CACurrentMediaTime()-ts.doubleValue>45.0){
        [[self liveFailedChannelTimestamps] removeObjectForKey:channelID];
        return NO;
    }
    return YES;
}

- (void)captureLiveZapSnapshotIfPossible {
    if(!self.playerBox||!self.playerBox.window||!self.firstRender||UIAccessibilityIsReduceMotionEnabled())return;
    [self dismissLiveZapSnapshotAnimated:NO];
    UIView *snap=[self.playerBox snapshotViewAfterScreenUpdates:NO];
    if(!snap)return;
    snap.frame=self.playerBox.bounds;
    snap.autoresizingMask=UIViewAutoresizingFlexibleWidth|UIViewAutoresizingFlexibleHeight;
    snap.userInteractionEnabled=NO;
    snap.accessibilityIdentifier=@"live-zap-snapshot";
    [self.playerBox insertSubview:snap atIndex:1];
    objc_setAssociatedObject(self, kLiveZapSnapshotViewKey, snap, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak typeof(self) weakSelf=self;
    __weak UIView *weakSnap=snap;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(1400*NSEC_PER_MSEC)),dispatch_get_main_queue(),^{
        RootViewController *owner=weakSelf;
        if(!owner||objc_getAssociatedObject(owner, kLiveZapSnapshotViewKey)!=weakSnap)return;
        [owner dismissLiveZapSnapshotAnimated:YES];
    });
}

- (void)dismissLiveZapSnapshotAnimated:(BOOL)animated {
    UIView *snap=objc_getAssociatedObject(self, kLiveZapSnapshotViewKey);
    if(!snap)return;
    objc_setAssociatedObject(self, kLiveZapSnapshotViewKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if(animated&&!UIAccessibilityIsReduceMotionEnabled()){
        [UIView animateWithDuration:0.20 animations:^{ snap.alpha=0.0; } completion:^(__unused BOOL finished){ [snap removeFromSuperview]; }];
    } else {
        [snap removeFromSuperview];
    }
}

- (void)zapLiveChannelByOffset:(NSInteger)offset {
    NSArray<NSDictionary *> *list=self.allChannels?:@[];
    if(list.count<2||offset==0)return;
    NSInteger current=-1;
    for(NSUInteger i=0;i<list.count;i++){
        if([[list[i][@"id"] description] isEqualToString:self.channelID?:@""]){current=(NSInteger)i;break;}
    }
    if(current<0)current=0;
    NSInteger step=offset>0?1:-1;
    NSInteger fallback=(current+offset+(NSInteger)list.count)%(NSInteger)list.count;
    NSInteger chosen=fallback;
    NSUInteger skipped=0;
    for(NSUInteger attempt=0;attempt<list.count-1;attempt++){
        NSInteger candidate=(current+offset+(NSInteger)attempt*step+(NSInteger)list.count*4)%(NSInteger)list.count;
        if(candidate==current)continue;
        NSString *candID=[list[(NSUInteger)candidate][@"id"] description]?:@"";
        if(![self isRecentlyFailedLiveChannelID:candID]){
            chosen=candidate;
            break;
        }
        skipped++;
    }
    [self captureLiveZapSnapshotIfPossible];
    HostHapticSelection();
    [self playChannel:list[(NSUInteger)chosen] route:nil];
    NSString *name=[list[(NSUInteger)chosen][@"name"] description]?:@"频道";
    NSString *toast=skipped>0?[NSString stringWithFormat:@"切换至 %@（已跳过异常频道）",name]:[NSString stringWithFormat:@"切换至 %@",name];
    [self showLiveFeedbackPill:toast];
}

- (void)showLiveFeedbackPill:(NSString *)text {
    if(!self.playerBox||!text.length)return;
    [HostToastHUD showText:text inView:self.playerBox];
}

- (void)installLiveGestureEnhancementsIfNeeded {
    if(!self.playerBox||[objc_getAssociatedObject(self, kLiveGesturesInstalledKey) boolValue])return;
    objc_setAssociatedObject(self, kLiveGesturesInstalledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    MPVolumeView *volView=[[MPVolumeView alloc] initWithFrame:CGRectMake(-1000,-1000,1,1)];
    volView.alpha=0.001;volView.userInteractionEnabled=NO;
    [self.playerBox addSubview:volView];
    objc_setAssociatedObject(self, kLiveVolumeViewKey, volView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIPanGestureRecognizer *pan=[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleLiveEnhancementPan:)];
    pan.maximumNumberOfTouches=1;
    pan.cancelsTouchesInView=NO;
    [self.playerBox addGestureRecognizer:pan];
}

- (void)handleLiveEnhancementPan:(UIPanGestureRecognizer *)pan {
    if([objc_getAssociatedObject(self, kLiveGestureLockKey) boolValue])return;
    CGPoint trans=[pan translationInView:self.playerBox];
    CGPoint loc=[pan locationInView:self.playerBox];
    CGSize size=self.playerBox.bounds.size;
    if(size.width<1||size.height<1)return;
    if(pan.state==UIGestureRecognizerStateBegan){
        objc_setAssociatedObject(self, kLivePanHandledKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        MPVolumeView *vv=objc_getAssociatedObject(self, kLiveVolumeViewKey);
        UISlider *slider=nil;
        for(UIView *s in vv.subviews)if([s isKindOfClass:UISlider.class]){slider=(UISlider *)s;break;}
        objc_setAssociatedObject(self, kLivePanStartVolKey, @(slider?slider.value:0.5f), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if(pan.state==UIGestureRecognizerStateChanged){
        if(fabs(trans.y)>fabs(trans.x)&&fabs(trans.y)>12&&loc.x>size.width*0.5){
            MPVolumeView *vv=objc_getAssociatedObject(self, kLiveVolumeViewKey);
            UISlider *slider=nil;
            for(UIView *s in vv.subviews)if([s isKindOfClass:UISlider.class]){slider=(UISlider *)s;break;}
            float startVol=[objc_getAssociatedObject(self, kLivePanStartVolKey) floatValue];
            float next=(float)MIN(1.0,MAX(0.0,startVol-(trans.y/MAX(160.0,size.height*0.6))));
            if(slider){slider.value=next;[slider sendActionsForControlEvents:UIControlEventValueChanged];}
            [self showLiveFeedbackPill:[NSString stringWithFormat:@"音量 %.0f%%",next*100.0]];
            objc_setAssociatedObject(self, kLivePanHandledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    } else if(pan.state==UIGestureRecognizerStateEnded){
        BOOL handled=[objc_getAssociatedObject(self, kLivePanHandledKey) boolValue];
        if(!handled&&fabs(trans.x)>64&&fabs(trans.x)>fabs(trans.y)*1.5){
            [self zapLiveChannelByOffset:(trans.x<0?1:-1)];
        }
    }
}

- (BOOL)canBecomeFirstResponder { return YES; }

- (NSArray<UIKeyCommand *> *)keyCommands {
    NSMutableArray<UIKeyCommand *> *cmds=[NSMutableArray arrayWithObjects:
        [UIKeyCommand commandWithTitle:@"上一频道" image:nil action:@selector(liveKeyPrevChannel) input:UIKeyInputUpArrow modifierFlags:0 propertyList:nil],
        [UIKeyCommand commandWithTitle:@"下一频道" image:nil action:@selector(liveKeyNextChannel) input:UIKeyInputDownArrow modifierFlags:0 propertyList:nil],
        [UIKeyCommand commandWithTitle:@"播放/暂停" image:nil action:@selector(togglePlayPause) input:@" " modifierFlags:0 propertyList:nil],
        [UIKeyCommand commandWithTitle:@"全屏" image:nil action:@selector(toggleFullscreen) input:@"f" modifierFlags:0 propertyList:nil],
        [UIKeyCommand commandWithTitle:@"静音" image:nil action:@selector(toggleMute) input:@"m" modifierFlags:0 propertyList:nil],
        [UIKeyCommand commandWithTitle:@"统计 HUD" image:nil action:@selector(toggleLiveStatsHUD) input:@"i" modifierFlags:0 propertyList:nil],
        [UIKeyCommand commandWithTitle:@"直播增强面板" image:nil action:@selector(presentLiveOverlayDrawer) input:@"d" modifierFlags:0 propertyList:nil],
        nil];
    return cmds;
}

- (void)liveKeyPrevChannel { [self zapLiveChannelByOffset:-1]; }
- (void)liveKeyNextChannel { [self zapLiveChannelByOffset:1]; }

@end
