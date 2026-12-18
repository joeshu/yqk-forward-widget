#import "RootViewController_Internal.h"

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
    [self.spinner stopAnimating];if(self.remoteCatchupActive){self.titleLabel.text=[NSString stringWithFormat:@"%@ · 回看",self.channelName?:@"频道"];self.titleLabel.hidden=NO;self.infoLabel.text=self.activeCatchupProgramTitle.length?[NSString stringWithFormat:@"回看中 · %@（点更多可返回直播）",self.activeCatchupProgramTitle]:@"回看中 · 点更多可返回直播";self.infoLabel.hidden=NO;HostStyleVideoOverlayGlassContainerWithTint(self.infoLabel,kHostRadiusChip,[UIColor.systemOrangeColor colorWithAlphaComponent:0.32]);self.playerTopScrim.hidden=NO;}else{HostClearVideoOverlayGlassContainer(self.infoLabel);self.infoLabel.hidden=YES;self.titleLabel.text=self.channelName;}[self recordStartupStage:@"frame"];[self endPlaybackPriority];[self updateNowPlaying];[self startLiveQualityBadgeTimer];
}
- (void)cicadaAdapter:(id)adapter didUpdateLoading:(BOOL)loading progress:(float)progress {
    if(adapter!=self.remoteAdapter||!self.firstRender)return;
    if(!self.remotePlaybackWanted||self.livePlaybackSuspendedForNavigation||UIApplication.sharedApplication.applicationState!=UIApplicationStateActive){
        self.liveBufferBegan=0;
        return;
    }
    CFTimeInterval now=CACurrentMediaTime();
    if(loading){
        if(!self.liveBufferBegan)self.liveBufferBegan=now;
        return;
    }
    if(!self.liveBufferBegan)return;
    double wait=now-self.liveBufferBegan;
    self.liveBufferBegan=0;
    if(wait<0.25)return;
    self.liveStallCount++;
    self.liveBufferTotal+=wait;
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
@end
