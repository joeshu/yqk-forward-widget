#import "RootViewController_Internal.h"
#import "HostGlassActionSheetViewController.h"

@implementation RootViewController (StreamMetrics)
- (void)player:(id)player vipRatePlayFailed:(NSError *)error {
    if (![NSThread isMainThread]) { NSUInteger generation=self.playbackGeneration; dispatch_async(dispatch_get_main_queue(), ^{ if(generation!=self.playbackGeneration)return; [self player:player vipRatePlayFailed:error]; }); return; }
    if (player != self.currentPlayer || !self.nativeRateController) return;
    [self log:@"SDK 高码率档位受限 (%ld)，自动平滑降档恢复", (long)error.code];
    __weak typeof(self) weakSelf = self;
    [self.nativeRateController handleVIPRateFailureForPlayer:player channelID:self.channelID reconfigFallback:^{ [weakSelf playSelectedNativeRouteOrChannel]; }];
}
- (void)startRemoteProgressWatchdogForItem:(AVPlayerItem *)item generation:(NSUInteger)generation {
    __weak typeof(self) ownerRef=self;
    self.remoteProgressWatchdog=[NSTimer timerWithTimeInterval:5 repeats:YES block:^(NSTimer *timer){
        RootViewController *owner=ownerRef;
        if(!owner){[timer invalidate];return;}
        [owner checkRemotePlaybackProgressForItem:item generation:generation];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.remoteProgressWatchdog forMode:NSRunLoopCommonModes];
}
- (void)stopRemoteProgressWatchdog {
    [self.remoteProgressWatchdog invalidate];self.remoteProgressWatchdog=nil;
    self.remoteProgressSampleTime=0;self.remoteProgressLastAdvanceTime=0;
}
- (void)checkRemotePlaybackProgressForItem:(AVPlayerItem *)item generation:(NSUInteger)generation {
    if(generation!=self.playbackGeneration || item!=self.avPlayer.currentItem)return;
    BOOL shouldMonitor=UIApplication.sharedApplication.applicationState==UIApplicationStateActive &&
        [PlaybackCoordinator shared].currentSession==(id<PlaybackSession>)self &&
        self.remotePlaybackWanted && !self.livePlaybackSuspendedForNavigation &&
        !self.remotePlaybackFailed && !self.remoteFailureRecoveryPending &&
        !self.remoteCatchupActive && item.status==AVPlayerItemStatusReadyToPlay;
    NSTimeInterval now=CACurrentMediaTime();
    double position=CMTimeGetSeconds(self.avPlayer.currentTime);
    if(!shouldMonitor || !isfinite(position) || position<0){
        self.remoteProgressSampleTime=0;
        self.remoteProgressLastAdvanceTime=0;
        return;
    }
    // An interval missed while the app was inactive or the main thread was
    // suspended cannot establish that playback itself was stalled.
    if(self.remoteProgressSampleTime<=0 || now-self.remoteProgressSampleTime>10 ||
       fabs(position-self.remoteProgressPosition)>0.25){
        self.remoteProgressLastAdvanceTime=now;
        self.remoteProgressPosition=position;
    }
    self.remoteProgressSampleTime=now;
    if(now-self.remoteProgressLastAdvanceTime<25)return;

    self.remoteProgressLastAdvanceTime=now;
    [RuntimeDiagnostics.shared recordEvent:@"live_playback_progress_timeout" category:@"playback" fields:@{
        @"player":@"AVPlayer", @"timeout_seconds":@25,
        @"playback_generation":@(generation), @"retry_count":@(self.remoteRetryCount),
        @"correlation_id":self.currentPlaybackTraceID?:@""}];
    self.titleLabel.hidden=NO;
    self.infoLabel.hidden=NO;
    self.titleLabel.text=[NSString stringWithFormat:@"%@ · 正在恢复",self.channelName?:@"频道"];
    HostClearVideoOverlayGlassContainer(self.infoLabel);
    self.infoLabel.text=@"播放长时间未推进，正在尝试恢复。";
    if(self.remoteRetryCount<1){
        self.remoteRetryCount++;
        NSString *url=self.currentRemoteURL?:@"";
        NSDictionary *retry=@{@"id":self.channelID?:url,@"name":self.channelName?:url,
                              @"remoteURL":url,@"nativePlainRoute":@(self.nativePlainRouteActive),
                              @"headers":self.currentRemoteHeaders?:@{}};
        [self log:@"直播播放长时间未推进 · 同源重连 1/1"];
        [self startRemoteChannel:retry];
    }else{
        [self log:@"直播播放长时间未推进 · 尝试同台备用源"];
        [self tryAlternateSource];
    }
}

- (NSString *)formatBitrateMbps:(double)bps {
    return [self formatBitrateMbps:bps timedOut:NO];
}
- (NSString *)formatBitrateMbps:(double)bps timedOut:(BOOL)timedOut {
    if (bps <= 0 || isnan(bps) || isinf(bps)) return timedOut ? @"暂无" : @"检测中";
    if (bps >= 1000000.0) return [NSString stringWithFormat:@"%.2f Mbps", bps / 1000000.0];
    return [NSString stringWithFormat:@"%.0f kbps", bps / 1000.0];
}
- (NSString *)resolutionTierTagForSize:(CGSize)size {
    CGFloat h = MIN(size.width, size.height);
    if (h <= 0) return @"";
    if (h >= 2160) return @"4K UHD";
    if (h >= 1080) return @"1080P FHD";
    if (h >= 720) return @"720P HD";
    if (h >= 480) return @"540P SD";
    return @"SD";
}
- (NSString *)codecNameFromFourCC:(FourCharCode)subType {
    switch (subType) {
        case 'avc1': case 'avc3': return @"H.264";
        case 'hvc1': case 'hev1': return @"HEVC (H.265)";
        case 'mp4a': case 'aac ': return @"AAC";
        case 'ac-3': return @"AC-3";
        case 'ec-3': return @"E-AC-3";
        default: return @"";
    }
}
- (NSDictionary *)collectLiveStreamMetrics {
    NSString *engine = self.remoteAdapter ? ([self.remoteAdapter isKindOfClass:MediaPlaybackMPVAdapter.class]?@"MPV":@"CicadaPlayer") : (self.avPlayer ? @"AVPlayer" : (self.cicadaPlayer ? @"CicadaPlayer" : (self.currentPlayer ? @"CNPlayer (原生)" : @"等待播放")));
    CGSize videoSize = self.liveVideoSize;
    double bitrateBps = self.liveBitrateBps;
    double peakBps = self.livePeakBitrateBps;
    double fps = self.liveFPS;
    NSString *videoCodec = self.liveVideoCodec ?: @"";
    NSString *audioCodec = self.liveAudioCodec ?: @"";
    NSTimeInterval bufferedSec = -1;
    NSInteger droppedFrames = 0;
    NSInteger stalls = self.liveStallCount;
    NSString *nodeInfo = @"";

    if (self.avPlayer.currentItem) {
        AVPlayerItem *item = self.avPlayer.currentItem;
        if (item.presentationSize.width > 0 && item.presentationSize.height > 0) {
            videoSize = item.presentationSize;
        }
        for (AVPlayerItemTrack *track in item.tracks) {
            AVAssetTrack *at = track.assetTrack;
            if (!at) continue;
            if ([at.mediaType isEqualToString:AVMediaTypeVideo]) {
                if (videoSize.width <= 0 && at.naturalSize.width > 0) {
                    CGSize transformed = CGSizeApplyAffineTransform(at.naturalSize, at.preferredTransform);
                    videoSize = CGSizeMake(fabs(transformed.width), fabs(transformed.height));
                }
                if (at.nominalFrameRate > 0) fps = at.nominalFrameRate;
                if (!videoCodec.length && at.formatDescriptions.count) {
                    CMFormatDescriptionRef fmt = (__bridge CMFormatDescriptionRef)at.formatDescriptions.firstObject;
                    if (fmt) videoCodec = [self codecNameFromFourCC:CMFormatDescriptionGetMediaSubType(fmt)];
                }
            } else if ([at.mediaType isEqualToString:AVMediaTypeAudio]) {
                if (!audioCodec.length && at.formatDescriptions.count) {
                    CMFormatDescriptionRef fmt = (__bridge CMFormatDescriptionRef)at.formatDescriptions.firstObject;
                    if (fmt) audioCodec = [self codecNameFromFourCC:CMFormatDescriptionGetMediaSubType(fmt)];
                }
            }
        }
        AVPlayerItemAccessLogEvent *event = item.accessLog.events.lastObject;
        if (event) {
            double obs = event.observedBitrate;
            double ind = event.indicatedBitrate;
            if (obs > 0 && !isnan(obs)) bitrateBps = obs;
            else if (ind > 0 && !isnan(ind)) bitrateBps = ind;
            else if (event.segmentsDownloadedDuration > 0 && event.numberOfBytesTransferred > 0) {
                bitrateBps = (event.numberOfBytesTransferred * 8.0) / event.segmentsDownloadedDuration;
            }
            if (ind > 0 && !isnan(ind)) peakBps = MAX(peakBps, ind);
            if (obs > 0 && !isnan(obs)) peakBps = MAX(peakBps, obs);
            droppedFrames = event.numberOfDroppedVideoFrames;
            stalls = MAX(stalls, event.numberOfStalls);
            if (event.URI.length) {
                NSString *host = [NSURL URLWithString:event.URI].host;
                if (host.length) nodeInfo = host;
            }
        }
        NSValue *rangeVal = item.loadedTimeRanges.firstObject;
        if (rangeVal) {
            CMTimeRange range = rangeVal.CMTimeRangeValue;
            double endSec = CMTimeGetSeconds(CMTimeRangeGetEnd(range));
            double curSec = CMTimeGetSeconds(item.currentTime);
            if (!isnan(endSec) && !isnan(curSec) && endSec >= curSec) {
                bufferedSec = endSec - curSec;
            }
        }
    } else if (self.remoteAdapter) {
        NSDictionary *stats = [self.remoteAdapter respondsToSelector:@selector(playbackStatistics)] ? [self.remoteAdapter playbackStatistics] : nil;
        if ([stats isKindOfClass:NSDictionary.class]) {
            double sw = [stats[@"width"] doubleValue], sh = [stats[@"height"] doubleValue];
            if (sw > 0 && sh > 0) videoSize = CGSizeMake(sw, sh);
            if ([stats[@"fps"] isKindOfClass:NSNumber.class] && [stats[@"fps"] doubleValue] > 0) fps = [stats[@"fps"] doubleValue];
            if ([stats[@"videoBitrate"] isKindOfClass:NSNumber.class] && [stats[@"videoBitrate"] doubleValue] > 0) bitrateBps = [stats[@"videoBitrate"] doubleValue];
            if ([stats[@"droppedFrames"] isKindOfClass:NSNumber.class]) droppedFrames = [stats[@"droppedFrames"] integerValue];
            if ([stats[@"bufferedAheadSeconds"] isKindOfClass:NSNumber.class]) bufferedSec = [stats[@"bufferedAheadSeconds"] doubleValue];
            else if ([stats[@"cacheSeconds"] isKindOfClass:NSNumber.class]) bufferedSec = [stats[@"cacheSeconds"] doubleValue];
            if ([stats[@"videoCodec"] isKindOfClass:NSString.class] && ![stats[@"videoCodec"] isEqual:@"unknown"]) videoCodec = [stats[@"videoCodec"] uppercaseString];
            if ([stats[@"audioCodec"] isKindOfClass:NSString.class] && ![stats[@"audioCodec"] isEqual:@"unknown"]) audioCodec = [stats[@"audioCodec"] uppercaseString];
            if ([stats[@"hwdec"] isKindOfClass:NSString.class] && ![stats[@"hwdec"] isEqual:@"unknown"] && [stats[@"hwdec"] length]) {
                nodeInfo = [stats[@"hwdec"] isEqual:@"no"] ? @"软解" : [NSString stringWithFormat:@"硬解 (%@)", stats[@"hwdec"]];
            }
        }
        if (videoSize.width <= 0 && [self.remoteAdapter isKindOfClass:MediaPlaybackMPVAdapter.class]) {
            NSDictionary *snap = [(MediaPlaybackMPVAdapter *)self.remoteAdapter playbackStatsSnapshot];
            double sw = [snap[@"width"] doubleValue], sh = [snap[@"height"] doubleValue];
            if (sw > 0 && sh > 0) videoSize = CGSizeMake(sw, sh);
            if (fps <= 0 && [snap[@"fps"] doubleValue] > 0) fps = [snap[@"fps"] doubleValue];
            if (bitrateBps <= 0 && [snap[@"bitrateKbps"] doubleValue] > 0) bitrateBps = [snap[@"bitrateKbps"] doubleValue] * 1000.0;
        }
        if ((!videoCodec.length || !audioCodec.length) && [self.remoteAdapter respondsToSelector:@selector(availableTracks)]) {
            for (NSDictionary *t in [self.remoteAdapter availableTracks]) {
                if (![t isKindOfClass:NSDictionary.class]) continue;
                NSString *type = t[@"type"], *name = t[@"name"];
                if (![name isKindOfClass:NSString.class]) continue;
                if ([type isEqualToString:@"video"] && !videoCodec.length && name.length) videoCodec = name;
                else if ([type isEqualToString:@"audio"] && !audioCodec.length && name.length) audioCodec = name;
            }
        }
        if (bufferedSec < 0 && self.remoteAdapter.bufferedPosition > self.remoteAdapter.currentPosition) {
            bufferedSec = self.remoteAdapter.bufferedPosition - self.remoteAdapter.currentPosition;
        }
    } else if (self.currentPlayer) {
        nodeInfo = [NativeCDNPreference observedCDNDescriptionForPlayer:self.currentPlayer] ?: @"";
        NSDictionary *sdkMetrics = [NativeCDNPreference observedStreamMetricsForPlayer:self.currentPlayer];
        double sw = [sdkMetrics[@"width"] doubleValue], sh = [sdkMetrics[@"height"] doubleValue];
        if (sw > 0 && sh > 0) videoSize = CGSizeMake(sw, sh);
        double sbr = [sdkMetrics[@"bitrateBps"] doubleValue];
        if (sbr > 0) bitrateBps = sbr;
        double sfps = [sdkMetrics[@"fps"] doubleValue];
        if (sfps > 0) fps = sfps;
        NSString *svc = [sdkMetrics[@"videoCodec"] isKindOfClass:NSString.class] ? sdkMetrics[@"videoCodec"] : @"";
        if (svc.length) videoCodec = svc;
        NSString *sac = [sdkMetrics[@"audioCodec"] isKindOfClass:NSString.class] ? sdkMetrics[@"audioCodec"] : @"";
        if (sac.length) audioCodec = sac;
        double sbuf = [sdkMetrics[@"bufferedSec"] doubleValue];
        if (sbuf > 0) bufferedSec = sbuf;
        if (videoSize.width <= 0 || videoSize.height <= 0) {
            double rw = [self.requestedNativeRoute[@"w"] doubleValue];
            double rh = [self.requestedNativeRoute[@"h"] doubleValue];
            if (rw > 0 && rh > 0) {
                videoSize = CGSizeMake(rw, rh);
            } else if ([self.routeName containsString:@"4K"]) {
                videoSize = CGSizeMake(3840, 2160);
            } else if ([self.routeName containsString:@"1080"] || [self.routeName containsString:@"超高清"]) {
                videoSize = CGSizeMake(1920, 1080);
            } else if ([self.routeName containsString:@"720"] || [self.routeName containsString:@"高清"]) {
                videoSize = CGSizeMake(1280, 720);
            }
        }
    }

    if (videoSize.width > 0 && videoSize.height > 0) self.liveVideoSize = videoSize;
    if (bitrateBps > 0) {
        self.liveBitrateBps = bitrateBps;
        self.livePeakBitrateBps = MAX(self.livePeakBitrateBps, bitrateBps);
        peakBps = MAX(peakBps, self.livePeakBitrateBps);
    }
    if (fps > 0) self.liveFPS = fps;
    if (videoCodec.length) self.liveVideoCodec = videoCodec;
    if (audioCodec.length) self.liveAudioCodec = audioCodec;

    BOOL metricsTimedOut = self.firstRender && self.playStartedAt > 0 && (CACurrentMediaTime() - (self.playStartedAt + self.firstFrameSeconds)) >= 10.0;
    NSString *tier = [self resolutionTierTagForSize:videoSize];
    NSString *resLong = videoSize.width > 0
        ? (tier.length ? [NSString stringWithFormat:@"%.0f × %.0f (%@)", videoSize.width, videoSize.height, tier] : [NSString stringWithFormat:@"%.0f × %.0f", videoSize.width, videoSize.height])
        : (metricsTimedOut ? @"暂无" : @"等待视频信息");
    NSString *resShort = tier.length ? [[tier componentsSeparatedByString:@" "] firstObject] : (videoSize.width > 0 ? [NSString stringWithFormat:@"%.0fP", MIN(videoSize.width, videoSize.height)] : @"—");
    NSString *bitrateStr = [self formatBitrateMbps:bitrateBps timedOut:metricsTimedOut];
    NSString *bitrateShort = bitrateBps >= 1000000.0 ? [NSString stringWithFormat:@"%.1fM", bitrateBps / 1000000.0] : (bitrateBps > 0 ? [NSString stringWithFormat:@"%.0fK", bitrateBps / 1000.0] : @"—");
    NSString *peakStr = peakBps > 0 ? [self formatBitrateMbps:peakBps timedOut:metricsTimedOut] : (metricsTimedOut ? @"暂无" : @"—");
    NSString *fpsStr = fps > 0 ? [NSString stringWithFormat:@"%.0f FPS", fps] : (metricsTimedOut ? @"暂无" : @"—");
    NSString *codecStr = videoCodec.length ? (audioCodec.length ? [NSString stringWithFormat:@"%@ / %@", videoCodec, audioCodec] : videoCodec) : (metricsTimedOut ? @"未知" : @"检测中");
    NSString *codecShort = videoCodec.length ? [[videoCodec componentsSeparatedByString:@" "] firstObject] : @"—";
    NSString *bufferStr = bufferedSec >= 0 ? [NSString stringWithFormat:@"%.1f 秒", bufferedSec] : (self.firstRender ? @"实时流正常" : @"缓冲中");
    if (!nodeInfo.length && self.currentRemoteURL.length) {
        nodeInfo = [NSURL URLWithString:self.currentRemoteURL].host ?: @"";
    }
    return @{
        @"engine": engine,
        @"resolution": resLong,
        @"resolutionShort": resShort,
        @"bitrate": bitrateStr,
        @"bitrateShort": bitrateShort,
        @"peakBitrate": peakStr,
        @"fps": fpsStr,
        @"codec": codecStr,
        @"codecShort": codecShort,
        @"buffer": bufferStr,
        @"droppedFrames": [NSString stringWithFormat:@"%ld 帧", (long)droppedFrames],
        @"stalls": [NSString stringWithFormat:@"%ld 次", (long)stalls],
        @"node": nodeInfo.length ? nodeInfo : @"自动调度"
    };
}
- (void)updateLiveQualityBadge {
    if (!self.playbackQualityBadgeBtn) return;
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive || self.activeTab >= 2) return;
    if (!self.firstRender) {
        [self.playbackQualityBadgeBtn setTitle:@"信息" forState:UIControlStateNormal];
        return;
    }
    NSDictionary *m = [self collectLiveStreamMetrics];
    NSString *res = m[@"resolutionShort"];
    NSString *br = m[@"bitrateShort"];
    NSString *badge = @"信息";
    if (res.length && ![res isEqualToString:@"—"] && br.length && ![br isEqualToString:@"—"]) {
        badge = [NSString stringWithFormat:@"%@·%@", res, br];
    } else if (res.length && ![res isEqualToString:@"—"]) {
        badge = res;
    } else if (br.length && ![br isEqualToString:@"—"]) {
        badge = br;
    }
    [self.playbackQualityBadgeBtn setTitle:badge forState:UIControlStateNormal];
}
- (void)startLiveQualityBadgeTimer {
    [self.liveQualityBadgeTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.liveQualityBadgeTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *timer) {
        RootViewController *owner = weakSelf;
        if (!owner) { [timer invalidate]; return; }
        [owner updateLiveQualityBadge];
    }];
    self.liveQualityBadgeTimer.tolerance = 0.4;
    [self updateLiveQualityBadge];
}
- (PlaybackInfoViewController *)playbackInformationPage {
    PlaybackInfoViewController *v = [PlaybackInfoViewController new];
    v.autoRefreshInterval = 1.5;
    __weak typeof(self) w = self;
    v.summaryProvider = ^NSDictionary * {
        if (!w || !w.channelID.length) return nil;
        NSDictionary *m = [w collectLiveStreamMetrics];
        return @{
            @"channelName": w.channelName ?: @"未选台",
            @"engine": m[@"engine"] ?: @"等待播放",
            @"resolution": m[@"resolutionShort"] ?: @"—",
            @"bitrate": m[@"bitrateShort"] ?: @"—",
            @"fps": m[@"fps"] ?: @"—",
            @"codec": m[@"codecShort"] ?: @"自动"
        };
    };
    NSArray *(^buildSections)(void) = ^NSArray * {
        if (!w) return @[];
        NSDictionary *m = [w collectLiveStreamMetrics];
        NSDictionary *ch = w.channelID.length ? [w channelWithID:w.channelID] : nil;
        NSUInteger altCount = ch ? [w sourceCountForChannel:ch] : 0;

        NSMutableArray *streamRows = [NSMutableArray arrayWithArray:@[
            @{@"title": @"视频分辨率", @"value": m[@"resolution"]},
            @{@"title": @"实时码率", @"value": m[@"bitrate"]},
            @{@"title": @"峰值带宽", @"value": m[@"peakBitrate"]},
            @{@"title": @"视频帧率", @"value": m[@"fps"]},
            @{@"title": @"编码格式", @"value": m[@"codec"]}
        ]];
        if (w.currentPlayer && !w.avPlayer && !w.remoteAdapter) {
            NSString *tierText = w.nativeRateController ? [w.nativeRateController playbackInfoSummaryText] : [CCTVNativeRateController displayTitleForTierID:[CCTVNativeRateController preferredTierID]];
            [streamRows addObject:@{@"title": @"画质档位", @"value": tierText}];
        }

        NSMutableArray *playerRows = [NSMutableArray arrayWithArray:@[
            @{@"title": @"频道名称", @"value": w.channelName ?: @"未选台"},
            @{@"title": @"频道 ID", @"value": w.channelID ?: @"—"},
            @{@"title": @"播放引擎", @"value": m[@"engine"]},
            @{@"title": @"首帧耗时", @"value": w.firstRender ? [NSString stringWithFormat:@"%.2f 秒", w.firstFrameSeconds] : @"等待画面"},
            @{@"title": @"缓冲健康度", @"value": m[@"buffer"]},
            @{@"title": @"丢帧 / 卡顿", @"value": [NSString stringWithFormat:@"%@ / %@", m[@"droppedFrames"], m[@"stalls"]]}
        ]];

        NSMutableArray *routeRows = [NSMutableArray arrayWithArray:@[
            @{@"title": @"线路方式", @"value": w.routeName ?: @"自动"},
            @{@"title": @"节点 / 服务", @"value": m[@"node"]},
            @{@"title": @"同台可用源", @"value": [NSString stringWithFormat:@"%lu 条", (unsigned long)MAX(1, altCount)]},
            @{@"title": @"应用版本", @"value": CCTVBuildTag()}
        ]];
        if (w.requestedNativeRoute[@"url"]) {
            [routeRows insertObject:@{@"title": @"所选线路来源", @"value": [w displaySafeSourceURL:w.requestedNativeRoute[@"url"]]} atIndex:1];
        } else if (w.currentRemoteURL.length) {
            [routeRows insertObject:@{@"title": @"当前流地址", @"value": [w displaySafeSourceURL:w.currentRemoteURL]} atIndex:1];
        }

        return @[
            @{@"title": @"流媒体画质参数", @"rows": streamRows},
            @{@"title": @"播放与缓冲状态", @"rows": playerRows},
            @{@"title": @"线路与节点诊断", @"rows": routeRows}
        ];
    };
    v.sectionsProvider = buildSections;
    v.rowsProvider = ^NSArray<NSDictionary *> * {
        NSMutableArray *flat = [NSMutableArray array];
        for (NSDictionary *sec in buildSections()) {
            [flat addObjectsFromArray:sec[@"rows"] ?: @[]];
        }
        return flat;
    };
    return v;
}
- (NSString *)displaySafeSourceURL:(NSString *)raw {
    NSURLComponents *components=[NSURLComponents componentsWithString:raw?:@""];
    if(!components.host.length||![@[@"http",@"https"] containsObject:components.scheme.lowercaseString])return @"播放地址已隐藏";
    BOOL hidden=components.user.length||components.password.length||components.query.length||components.path.length>1;
    components.user=nil;components.password=nil;components.fragment=nil;components.query=nil;components.path=@"";
    NSString *value=components.string?:@"播放地址已隐藏";
    return hidden?[value stringByAppendingString:@" · 凭据已隐藏"]:value;
}
- (void)updatePlayerChannelLogoForChannel:(NSDictionary *)channel {
    NSString *logo=[channel[@"logo"] isKindOfClass:NSString.class]?channel[@"logo"]:@"";NSString *identifier=[channel[@"id"] isKindOfClass:NSString.class]?channel[@"id"]:@"";
    BOOL showCornerLogo=(channel!=nil&&[ProfileStore isPlayerCornerLogoEnabledForChannel:channel]);
    self.playerChannelLogo.hidden=!showCornerLogo;
    if(!showCornerLogo){self.playerChannelLogo.image=nil;self.playerChannelLogo.accessibilityIdentifier=@"";self.playerChannelLogo.backgroundColor=UIColor.clearColor;self.playerChannelLogo.layer.cornerRadius=0;self.playerChannelLogo.clipsToBounds=NO;return;}
    if(logo.length){self.playerChannelLogo.image=CCTVChannelLogoImage(channel);self.playerChannelLogo.accessibilityIdentifier=logo;self.playerChannelLogo.backgroundColor=UIColor.clearColor;self.playerChannelLogo.layer.cornerRadius=0;self.playerChannelLogo.clipsToBounds=NO;if(self.firstRender)[[HostImageLoader shared] loadURL:logo intoImageView:self.playerChannelLogo];}
    else{self.playerChannelLogo.image=channel?CCTVChannelLogoImage(channel):nil;self.playerChannelLogo.accessibilityIdentifier=identifier.length?[@"channel-logo:" stringByAppendingString:identifier]:@"";BOOL dark=CCTVChannelNeedsDarkLogoBacking(channel,identifier);self.playerChannelLogo.backgroundColor=dark?[UIColor colorWithWhite:.10 alpha:1]:UIColor.clearColor;self.playerChannelLogo.layer.cornerRadius=dark?5:0;self.playerChannelLogo.clipsToBounds=dark;}
}
- (void)loadPlayerChannelLogoAfterFirstFrame {
    NSDictionary *activeChannel=[self channelWithID:self.channelID];
    if(activeChannel&&![ProfileStore isPlayerCornerLogoEnabledForChannel:activeChannel]){self.playerChannelLogo.hidden=YES;self.playerChannelLogo.image=nil;return;}
    NSString *url=self.playerChannelLogo.accessibilityIdentifier;if([NSURL URLWithString:url].host.length&&self.firstRender)[[HostImageLoader shared] loadURL:url intoImageView:self.playerChannelLogo];
}
- (NSArray<NSDictionary *> *)channelsMatchingPreviewSource:(NSString *)source {
    NSString *key=[source isKindOfClass:NSString.class]?[source stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]:@"";
    if(!key.length||[key isEqualToString:@"builtin:cctv"]){
        NSMutableArray<NSDictionary *> *native=[NSMutableArray array];
        for(NSDictionary *ch in self.allChannels){
            if(![ch isKindOfClass:NSDictionary.class])continue;
            NSString *remote=[ch[@"remoteURL"] isKindOfClass:NSString.class]?ch[@"remoteURL"]:@"";
            if(!remote.length||[ch[@"nativePlainRoute"] boolValue])[native addObject:ch];
        }
        return native.count?native:self.shownChannels;
    }
    NSDictionary *service=[self resourceServiceForSource:key];
    NSString *subURL=service?[ServiceStore subscriptionURLForService:service]?:@"":@"";
    NSMutableArray<NSDictionary *> *matched=[NSMutableArray array];
    for(NSDictionary *ch in self.allChannels){
        if(![ch isKindOfClass:NSDictionary.class])continue;
        id rawOwners=[ch objectForKey:@"subscriptionSources"];NSArray *owners=[rawOwners isKindOfClass:NSArray.class]?rawOwners:nil;
        BOOL belongs=NO;
        for(NSString *owner in owners){
            if([owner isEqualToString:key]||(subURL.length&&[owner isEqualToString:subURL])||[self subscriptionOwner:owner matchesLiveResourceSource:key]){
                belongs=YES;break;
            }
        }
        if(belongs)[matched addObject:ch];
    }
    return matched.count?matched:self.shownChannels;
}
- (void)handleProfileLogoOrMetadataChange:(NSNotification *)note {
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(),^{[self handleProfileLogoOrMetadataChange:note];});return;}
    NSDictionary *active=[self channelWithID:self.channelID];
    if(active)[self updatePlayerChannelLogoForChannel:active];
    NSString *changedSource=[note.object isKindOfClass:NSString.class]?note.object:nil;
    if(changedSource.length&&[ProfileStore isChannelPreviewEnabledForSource:changedSource]){
        [self refreshChannelPreviewSnapshotsForChannels:[self channelsMatchingPreviewSource:changedSource] force:YES];
    }else{
        [self refreshChannelPreviewSnapshotsForChannels:self.shownChannels force:NO];
    }
    if(self.isViewLoaded){[self reloadActiveCatalogView];[self refreshConfigurationPage];}
}
- (void)applyResourcePreviewOrTelemetryToggleForSource:(NSString *)source enabled:(BOOL)enabled isPreview:(BOOL)isPreview {
    NSDictionary *service=[self resourceServiceForSource:source];
    NSString *subURL=service?[ServiceStore subscriptionURLForService:service]?:@"":@"";
    if(isPreview){
        [ProfileStore setChannelPreviewEnabled:enabled forSource:source];
        if(subURL.length)[ProfileStore setChannelPreviewEnabled:enabled forSource:subURL];
        if(enabled)[self refreshChannelPreviewSnapshotsForChannels:[self channelsMatchingPreviewSource:source] force:YES];
    }else{
        [ProfileStore setChannelTelemetryEnabled:enabled forSource:source];
        if(subURL.length)[ProfileStore setChannelTelemetryEnabled:enabled forSource:subURL];
    }
    [self reloadActiveCatalogView];[self refreshConfigurationPage];
}
- (NSString *)channelPreviewCacheDirectory {
    static NSString *cachedDir=nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken,^{
        NSString *caches=NSSearchPathForDirectoriesInDomains(NSCachesDirectory,NSUserDomainMask,YES).firstObject;
        cachedDir=[caches stringByAppendingPathComponent:@"ChannelPreviewSnapshots"];
        [NSFileManager.defaultManager createDirectoryAtPath:cachedDir withIntermediateDirectories:YES attributes:nil error:NULL];
    });
    return cachedDir;
}
- (NSString *)channelPreviewDiskPathForChannelID:(NSString *)cid {
    if(!cid.length)return nil;
    uint64_t hash=1469598103934665603ULL;
    NSData *utf8=[cid dataUsingEncoding:NSUTF8StringEncoding];
    const uint8_t *bytes=utf8.bytes;
    for(NSUInteger i=0;i<utf8.length;i++){hash^=bytes[i];hash*=1099511628211ULL;}
    return [[self channelPreviewCacheDirectory] stringByAppendingPathComponent:[NSString stringWithFormat:@"snap_%016llx.jpg",hash]];
}
static BOOL CCTVPreviewImageHasValidVideoContent(UIImage *image) {
    CGImageRef cg = image.CGImage;
    if (!cg) return NO;
    size_t w = 16, h = 16;
    uint8_t pixels[16 * 16 * 4] = {0};
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(pixels, w, h, 8, w * 4, cs, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return YES;
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cg);
    CGContextRelease(ctx);
    NSUInteger nonDarkCount = 0;
    double sumLuma = 0.0, sumSqLuma = 0.0;
    NSUInteger sampleCount = w * 12; // Upper 75% (excluding bottom control-bar region)
    for (NSUInteger i = 0; i < sampleCount; i++) {
        uint8_t r = pixels[i * 4], g = pixels[i * 4 + 1], b = pixels[i * 4 + 2];
        double luma = 0.299 * r + 0.587 * g + 0.114 * b;
        sumLuma += luma;
        sumSqLuma += luma * luma;
        if (luma > 28.0 && (abs((int)r - (int)g) > 6 || abs((int)g - (int)b) > 6 || luma > 68.0)) {
            nonDarkCount++;
        }
    }
    double mean = sumLuma / (double)sampleCount;
    double variance = (sumSqLuma / (double)sampleCount) - (mean * mean);
    return nonDarkCount >= 8 || variance > 140.0;
}
- (UIImage *)cachedRealPreviewImageForChannelID:(NSString *)cid {
    if(!cid.length)return nil;
    if(!self.channelPreviewSnapshots)self.channelPreviewSnapshots=[NSMutableDictionary dictionary];
    UIImage *image=self.channelPreviewSnapshots[cid];
    if(image)return image;
    static NSCache<NSString *,NSDate *> *attempts;
    static dispatch_queue_t reader;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        attempts=[NSCache new];
        attempts.countLimit=512;
        reader=dispatch_queue_create("com.cctvhost.preview.disk", DISPATCH_QUEUE_SERIAL);
    });
    NSDate *last=[attempts objectForKey:cid];
    if(last&&-last.timeIntervalSinceNow<60)return nil;
    [attempts setObject:NSDate.date forKey:cid];
    __weak typeof(self) weakSelf=self;
    dispatch_async(reader, ^{
        RootViewController *owner=weakSelf;
        if(!owner)return;
        UIImage *cached=[UIImage imageWithContentsOfFile:[owner channelPreviewDiskPathForChannelID:cid]];
        if(!cached||!CCTVPreviewImageHasValidVideoContent(cached))return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if(owner.channelPreviewSnapshots[cid]||owner.channelPreviewSnapshots.count>=128)return;
            owner.channelPreviewSnapshots[cid]=cached;
            [owner reloadVisibleCatalogItemForChannelID:cid];
        });
    });
    return nil;
}
- (void)storeRealPreviewImage:(UIImage *)image forChannelID:(NSString *)cid {
    if(!image||!cid.length)return;
    if(!self.channelPreviewSnapshots)self.channelPreviewSnapshots=[NSMutableDictionary dictionary];
    if(!self.channelPreviewCapturedAt)self.channelPreviewCapturedAt=[NSMutableDictionary dictionary];
    if(self.channelPreviewSnapshots.count>=128){
        NSArray *keys=[self.channelPreviewSnapshots.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a,NSString *b){
            return [self.channelPreviewCapturedAt[a]?:@0 compare:self.channelPreviewCapturedAt[b]?:@0];
        }];
        [self.channelPreviewSnapshots removeObjectsForKeys:[keys subarrayWithRange:NSMakeRange(0,MAX((NSUInteger)1,keys.count/4))]];
    }
    self.channelPreviewSnapshots[cid]=image;
    self.channelPreviewCapturedAt[cid]=@(NSDate.date.timeIntervalSince1970);
    [self.channelPreviewRefreshPending removeObject:cid];
    NSString *path=[self channelPreviewDiskPathForChannelID:cid];
    if(path.length){
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW,0),^{
            NSData *jpg=UIImageJPEGRepresentation(image,0.78);
            if(jpg.length)[jpg writeToFile:path atomically:YES];
        });
    }
}
- (void)refreshChannelPreviewSnapshotsForChannels:(NSArray<NSDictionary *> *)channels force:(BOOL)force {
    if(!channels.count)return;
    if(!self.channelPreviewRefreshPending)self.channelPreviewRefreshPending=[NSMutableSet set];
    NSMutableArray<NSDictionary *> *candidates=[NSMutableArray array];
    for(NSDictionary *ch in channels){
        if(![ch isKindOfClass:NSDictionary.class])continue;
        if(![ProfileStore isChannelPreviewEnabledForChannel:ch])continue;
        NSString *cid=[ch[@"id"] isKindOfClass:NSString.class]?ch[@"id"]:@"";
        if(!cid.length)continue;
        if(force)[self.channelPreviewRefreshPending addObject:cid];
        [candidates addObject:ch];
    }
    NSUInteger limit=MIN((NSUInteger)6,candidates.count);
    for(NSUInteger idx=0;idx<limit;idx++){
        [self detectRealPreviewFrameForChannel:candidates[idx] force:force];
    }
}
- (void)detectRealPreviewFrameForChannel:(NSDictionary *)channel force:(BOOL)force {
    if(![channel isKindOfClass:NSDictionary.class])return;
    if(![ProfileStore isChannelPreviewEnabledForChannel:channel])return;
    if(CACurrentMediaTime()<self.playbackPriorityUntil)return;
    NSString *cid=[channel[@"id"] isKindOfClass:NSString.class]?channel[@"id"]:@"";
    if(!cid.length)return;
    if(!self.channelPreviewInflight)self.channelPreviewInflight=[NSMutableSet set];
    if(!self.channelPreviewGenerators)self.channelPreviewGenerators=[NSMutableDictionary dictionary];
    if(!self.channelPreviewCapturedAt)self.channelPreviewCapturedAt=[NSMutableDictionary dictionary];
    if(!self.channelPreviewRefreshPending)self.channelPreviewRefreshPending=[NSMutableSet set];
    BOOL isPendingRefresh=[self.channelPreviewRefreshPending containsObject:cid];
    if(!force&&!isPendingRefresh&&(self.channelPreviewCapturedAt[cid]!=nil||[self cachedRealPreviewImageForChannelID:cid]!=nil)){
        return;
    }
    if([self.channelPreviewInflight containsObject:cid]||self.channelPreviewInflight.count>=2)return;
    NSString *probeURLStr=[self primaryProbeURLForChannel:channel];
    NSURL *probeURL=probeURLStr.length?[NSURL URLWithString:probeURLStr]:nil;
    if(!probeURL||!probeURL.host.length||MediaCapabilityIsStreamURL(probeURL))return;
    [self.channelPreviewInflight addObject:cid];
    [self.channelPreviewRefreshPending removeObject:cid];
    self.channelPreviewCapturedAt[cid]=@(NSDate.date.timeIntervalSince1970);
    NSDictionary *rawHeaders=[channel[@"headers"] isKindOfClass:NSDictionary.class]?channel[@"headers"]:nil;
    NSDictionary *headers=rawHeaders.count?MediaPlaybackHeadersScopedToURL(rawHeaders,probeURL,probeURL):nil;
    NSDictionary *options=headers.count?@{@"AVURLAssetHTTPHeaderFieldsKey":headers}:nil;
    AVURLAsset *asset=[AVURLAsset URLAssetWithURL:probeURL options:options];
    AVAssetImageGenerator *generator=[AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
    generator.appliesPreferredTrackTransform=YES;
    generator.maximumSize=CGSizeMake(320,180);
    generator.requestedTimeToleranceBefore=kCMTimePositiveInfinity;
    generator.requestedTimeToleranceAfter=kCMTimePositiveInfinity;
    self.channelPreviewGenerators[cid]=generator;
    __weak typeof(self) weakSelf=self;
    __weak AVAssetImageGenerator *weakGen=generator;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(6.0*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
        RootViewController *owner=weakSelf;
        if(!owner)return;
        if(owner.channelPreviewGenerators[cid]==weakGen){
            [weakGen cancelAllCGImageGeneration];
            [owner.channelPreviewGenerators removeObjectForKey:cid];
            [owner.channelPreviewInflight removeObject:cid];
        }
    });
    [generator generateCGImagesAsynchronouslyForTimes:@[[NSValue valueWithCMTime:CMTimeMakeWithSeconds(0.1,600)]]
                                    completionHandler:^(__unused CMTime requestedTime,CGImageRef imageRef,__unused CMTime actualTime,AVAssetImageGeneratorResult result,__unused NSError *error){
        UIImage *captured=(result==AVAssetImageGeneratorSucceeded&&imageRef!=NULL)?[UIImage imageWithCGImage:imageRef]:nil;
        dispatch_async(dispatch_get_main_queue(),^{
            RootViewController *owner=weakSelf;if(!owner)return;
            [owner.channelPreviewInflight removeObject:cid];
            [owner.channelPreviewGenerators removeObjectForKey:cid];
            if(captured){
                [owner storeRealPreviewImage:captured forChannelID:cid];
                [owner reloadVisibleCatalogItemForChannelID:cid];
            }
            if(owner.channelPreviewRefreshPending.count){
                NSString *nextID=owner.channelPreviewRefreshPending.anyObject;
                NSDictionary *nextCh=nextID.length?[owner channelWithID:nextID]:nil;
                if(nextCh)[owner detectRealPreviewFrameForChannel:nextCh force:YES];
                else if(nextID.length)[owner.channelPreviewRefreshPending removeObject:nextID];
            }
        });
    }];
}
- (UIImage *)previewImageForChannel:(NSDictionary *)channel {
    if(![channel isKindOfClass:NSDictionary.class])return nil;
    if(![ProfileStore isChannelPreviewEnabledForChannel:channel])return nil;
    NSString *cid=[channel[@"id"] isKindOfClass:NSString.class]?channel[@"id"]:@"";
    if(!cid.length)return nil;
    UIImage *realSnapshot=[self cachedRealPreviewImageForChannelID:cid];
    BOOL needsRefresh=[self.channelPreviewRefreshPending containsObject:cid];
    if(needsRefresh){
        [self detectRealPreviewFrameForChannel:channel force:YES];
    }
    return realSnapshot;
}
- (void)captureLivePreviewSnapshotForChannelID:(NSString *)cid {
    if(!cid.length||!self.firstRender)return;
    NSDictionary *ch=[self channelWithID:cid];
    if(ch&&![ProfileStore isChannelPreviewEnabledForChannel:ch])return;
    // Capture directly from rendered player surface (zero extra network/decoder contention during startup).
    UIView *videoSurface=self.playerBox;
    if(!videoSurface||CGRectIsEmpty(videoSurface.bounds))return;
    UIGraphicsImageRendererFormat *fmt=[UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale=1.0;fmt.opaque=YES;
    UIGraphicsImageRenderer *renderer=[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(160,90) format:fmt];
    UIImage *snap=[renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *ctx){
        [videoSurface drawViewHierarchyInRect:CGRectMake(0,0,160,90) afterScreenUpdates:NO];
    }];
    if(snap&&CCTVPreviewImageHasValidVideoContent(snap)){
        [self storeRealPreviewImage:snap forChannelID:cid];
        [self reloadVisibleCatalogItemForChannelID:cid];
    }
}
- (NSString *)primaryProbeURLForChannel:(NSDictionary *)channel {
    if(![channel isKindOfClass:NSDictionary.class])return @"";
    NSString *remote=[channel[@"remoteURL"] isKindOfClass:NSString.class]?channel[@"remoteURL"]:@"";
    if([ProfileStore isHTTP:remote]||MediaCapabilityIsStreamURL([NSURL URLWithString:remote]))return remote;
    NSArray *routes=[channel[@"routes"] isKindOfClass:NSArray.class]?channel[@"routes"]:@[];
    for(NSDictionary *r in routes){
        if(![r isKindOfClass:NSDictionary.class])continue;
        NSString *u=[r[@"url"] isKindOfClass:NSString.class]?r[@"url"]:@"";
        if([ProfileStore isHTTP:u])return u;
    }
    return @"";
}
- (NSString *)telemetryBadgeTextForChannel:(NSDictionary *)channel color:(UIColor * __autoreleasing *)colorOut {
    NSString *cid=[channel[@"id"] isKindOfClass:NSString.class]?channel[@"id"]:@"";
    NSDictionary *entry=cid.length?self.channelTelemetryStore[cid]:nil;
    NSString *url=[self primaryProbeURLForChannel:channel];
    if(!url.length)return @"未测";
    if([self.channelTelemetryInflight containsObject:cid])return @"检测";
    BOOL sameURL=[entry[@"probeURL"] isEqual:url];
    if(!entry||!sameURL)return @"未测";
    if(NSDate.date.timeIntervalSince1970-[entry[@"ts"] doubleValue]>=60.0)return @"过期";
    if(![entry[@"ok"] boolValue]){
        if(colorOut)*colorOut=[UIColor colorWithRed:1.0 green:0.32 blue:0.28 alpha:1.0];
        return @"失败";
    }
    if(entry[@"firstFrameMs"])return [NSString stringWithFormat:@"首帧 %.0fms",[entry[@"firstFrameMs"] doubleValue]];
    double ms=[(entry[@"mediaFirstByteMs"] ?: entry[@"requestMs"]) doubleValue];
    double kbps=[entry[@"sampleKBps"] doubleValue];
    if(colorOut){
        *colorOut=(ms>350.0)?[UIColor colorWithRed:1.0 green:0.68 blue:0.18 alpha:1.0]:[UIColor colorWithRed:0.19 green:0.82 blue:0.35 alpha:1.0];
    }
    if(kbps>=1024.0 && ms>0)return [NSString stringWithFormat:@"%.1fM/s · %.0fms",kbps/1024.0,ms];
    if(kbps>0 && ms>0)return [NSString stringWithFormat:@"%.0fK/s · %.0fms",kbps,ms];
    if(ms>0)return [NSString stringWithFormat:@"%.0fms",ms];
    return @"可达";
}
- (NSString *)telemetryAccessibilityValueForChannel:(NSDictionary *)channel selected:(BOOL)selected {
    NSMutableArray<NSString *> *details=[NSMutableArray array];
    if(selected){
        if(self.nativePlaybackFailed||self.remotePlaybackFailed)[details addObject:@"当前频道，播放失败，可重试"];
        else if(self.firstRender)[details addObject:[self sessionIsPlaying]?@"正在播放":@"当前频道，已暂停"];
        else if([self sessionHasContent]||CACurrentMediaTime()<self.playbackPriorityUntil)[details addObject:@"当前频道，正在连接"];
        else [details addObject:@"当前频道"];
        if(self.firstRender&&self.firstFrameSeconds>0)[details addObject:[NSString stringWithFormat:@"首帧 %.1f 秒",self.firstFrameSeconds]];
    }
    if(![ProfileStore isChannelTelemetryEnabledForChannel:channel])return details.count?[details componentsJoinedByString:@"；"]:@"频道";
    NSString *cid=[channel[@"id"] isKindOfClass:NSString.class]?channel[@"id"]:@"";
    NSDictionary *entry=self.channelTelemetryStore[cid];
    NSString *url=[self primaryProbeURLForChannel:channel];
    if(!url.length)[details addObject:@"连接检测不可用"];
    else if([self.channelTelemetryInflight containsObject:cid])[details addObject:@"连接检测中"];
    else if(!entry||![entry[@"probeURL"] isEqual:url])[details addObject:@"连接尚未检测"];
    else if(NSDate.date.timeIntervalSince1970-[entry[@"ts"] doubleValue]>=60.0)[details addObject:@"连接检测已过期"];
    else if(![entry[@"ok"] boolValue])[details addObject:[NSString stringWithFormat:@"连接检测失败，HTTP 状态 %ld",(long)[entry[@"status"] integerValue]]];
    else {
        if(entry[@"firstFrameMs"]){
            [details addObject:[NSString stringWithFormat:@"播放首帧 %.0f 毫秒",[entry[@"firstFrameMs"] doubleValue]]];
            return [details componentsJoinedByString:@"，"];
        }
        NSUInteger bytes=[entry[@"sampleBytes"] unsignedIntegerValue];
        double kbps=[entry[@"sampleKBps"] doubleValue];
        NSString *sample=bytes?[NSString stringWithFormat:@"样本 %.1f KB，样本吞吐 %.0f KB/s",bytes/1024.0,kbps]:@"服务器接受了连接，但未返回样本数据";
        if(entry[@"mediaFirstByteMs"])[details addObject:[NSString stringWithFormat:@"媒体首字节 %.0f 毫秒",[entry[@"mediaFirstByteMs"] doubleValue]]];
        [details addObject:[NSString stringWithFormat:@"连接可达，HTTP %ld，响应头 %.0f 毫秒，%@",(long)[entry[@"status"] integerValue],[entry[@"requestMs"] doubleValue],sample]];
    }
    return details.count?[details componentsJoinedByString:@"；"]:@"频道";
}
- (void)probeTelemetryForChannel:(NSDictionary *)channel {
    if(CACurrentMediaTime()<self.playbackPriorityUntil)return;
    NSString *cid=[channel[@"id"] isKindOfClass:NSString.class]?channel[@"id"]:@"";
    if(!cid.length)return;
    if(!self.channelTelemetryStore)self.channelTelemetryStore=[NSMutableDictionary dictionary];
    if(!self.channelTelemetryInflight)self.channelTelemetryInflight=[NSMutableSet set];
    if(!self.channelTelemetryTasks)self.channelTelemetryTasks=[NSMutableDictionary dictionary];
    NSString *probeURLStr=[self primaryProbeURLForChannel:channel];
    NSURL *probeURL=probeURLStr.length?[NSURL URLWithString:probeURLStr]:nil;
    if(!probeURL||!probeURL.host.length||MediaCapabilityIsStreamURL(probeURL))return;
    NSDictionary *existing=self.channelTelemetryStore[cid];
    NSTimeInterval now=NSDate.date.timeIntervalSince1970;
    if(existing&&[existing[@"probeURL"] isEqual:probeURLStr]&&(now-[existing[@"ts"] doubleValue])<60.0)return;
    if(![existing[@"probeURL"] isEqual:probeURLStr])[self.channelTelemetryStore removeObjectForKey:cid];
    if([self.channelTelemetryInflight containsObject:cid]||self.channelTelemetryInflight.count>=3)return;
    [self.channelTelemetryInflight addObject:cid];
    __weak typeof(self) weakSelf=self;
    NSDictionary *rawHeaders=[channel[@"headers"] isKindOfClass:NSDictionary.class]?channel[@"headers"]:nil;
    MediaChannelProbe *probe=[MediaChannelProbe new];self.channelTelemetryTasks[cid]=probe;
    [probe startWithURL:probeURL headers:rawHeaders completion:^(NSDictionary<NSString *,id> *result){
        dispatch_async(dispatch_get_main_queue(),^{
            RootViewController *owner=weakSelf;if(!owner)return;
            [owner.channelTelemetryInflight removeObject:cid];[owner.channelTelemetryTasks removeObjectForKey:cid];
            if(owner.channelTelemetryStore.count>=256){
                NSArray *keys=[owner.channelTelemetryStore keysSortedByValueUsingComparator:^NSComparisonResult(NSDictionary *a,NSDictionary *b){
                    return [a[@"ts"]?:@0 compare:b[@"ts"]?:@0];
                }];
                [owner.channelTelemetryStore removeObjectsForKeys:[keys subarrayWithRange:NSMakeRange(0,MAX((NSUInteger)1,keys.count/4))]];
            }
            NSMutableDictionary *entry=[result mutableCopy];entry[@"probeURL"]=probeURLStr;entry[@"ts"]=@(NSDate.date.timeIntervalSince1970);owner.channelTelemetryStore[cid]=entry;
            [owner reloadVisibleCatalogItemForChannelID:cid];
        });
    }];
}
- (void)applyResourceChannelLogoToggleForSource:(NSString *)source enabled:(BOOL)enabled cornerOnly:(BOOL)cornerOnly {
    NSDictionary *service=[self resourceServiceForSource:source];
    NSString *subURL=service?[ServiceStore subscriptionURLForService:service]?:@"":@"";
    if(cornerOnly){
        [ProfileStore setPlayerCornerLogoEnabled:enabled forSource:source];
        if(subURL.length)[ProfileStore setPlayerCornerLogoEnabled:enabled forSource:subURL];
    }else{
        [ProfileStore setChannelLogoEnabled:enabled forSource:source];
        if(subURL.length)[ProfileStore setChannelLogoEnabled:enabled forSource:subURL];
    }
    NSDictionary *active=[self channelWithID:self.channelID];
    if(active)[self updatePlayerChannelLogoForChannel:active];
    [self reloadActiveCatalogView];[self refreshConfigurationPage];
}
- (NSArray<NSDictionary *> *)sameStationAlternateChannelsForChannel:(NSDictionary *)channel {
    if(![channel isKindOfClass:NSDictionary.class])return @[];
    NSString *targetID=[channel[@"id"] isKindOfClass:NSString.class]?channel[@"id"]:@"";
    NSString *targetName=[channel[@"name"] isKindOfClass:NSString.class]?channel[@"name"]:@"";
    NSString *canonical=[ProfileStore canonicalStationIDForChannel:channel];
    NSString *groupKey=CCTVRouteGroupKey(channel);
    NSSet *disabled=[NSSet setWithArray:[NSUserDefaults.standardUserDefaults arrayForKey:@"disabledSubscriptions"]?:@[]];
    NSMutableArray<NSDictionary *> *matches=[NSMutableArray array];
    NSMutableSet<NSString *> *seenIDs=[NSMutableSet set];
    if(targetID.length)[seenIDs addObject:targetID];
    for(NSDictionary *candidate in self.allChannels){
        NSString *cid=[candidate[@"id"] isKindOfClass:NSString.class]?candidate[@"id"]:@"";
        if(!cid.length||[seenIDs containsObject:cid])continue;
        BOOL isRemote=[candidate[@"remoteURL"] length]>0;
        if(isRemote){
            NSMutableSet *owners=[NSMutableSet setWithArray:[ProfileStore subscriptionSourcesForChannel:candidate]];
            [owners minusSet:disabled];
            if(!owners.count)continue;
        }else if(!CCTVBoolPreference(@"nativeChannelsEnabled",YES)){
            continue;
        }
        NSString *candCanonical=[ProfileStore canonicalStationIDForChannel:candidate];
        BOOL sameStation=(canonical.length&&[canonical isEqualToString:candCanonical])||
                         (groupKey.length&&[groupKey isEqualToString:CCTVRouteGroupKey(candidate)])||
                         (targetName.length&&[targetName isEqualToString:candidate[@"name"]]);
        if(sameStation){
            [seenIDs addObject:cid];
            [matches addObject:candidate];
        }
    }
    return matches.copy;
}
- (void)matchOfficialStationLogosAndEPGForSource:(NSString *)source {
    NSDictionary *service=[self resourceServiceForSource:source];
    NSString *effectiveSource=service?([ServiceStore subscriptionURLForService:service]?:source):source;
    NSUInteger matchedCount=0;
    NSMutableArray *updatedChannels=[NSMutableArray arrayWithCapacity:self.allChannels.count];
    for(NSDictionary *ch in self.allChannels){
        BOOL belongs=NO;
        if(!effectiveSource.length){
            belongs=![ch[@"remoteURL"] length];
        }else{
            for(NSString *owner in [ProfileStore subscriptionSourcesForChannel:ch]){
                if([self subscriptionOwner:owner matchesLiveResourceSource:effectiveSource]){belongs=YES;break;}
            }
        }
        if(!belongs){[updatedChannels addObject:ch];continue;}
        NSString *canonical=[ProfileStore canonicalStationIDForChannel:ch];
        if(canonical.length){
            matchedCount++;
            NSMutableDictionary *mut=[ch mutableCopy];
            if(![mut[@"epgID"] length])mut[@"epgID"]=canonical;
            if(![mut[@"group"] length]||[mut[@"group"] isEqualToString:@"订阅"]){
                if([canonical hasPrefix:@"cctv"])mut[@"group"]=@"央视";
                else if([canonical hasPrefix:@"cetv"])mut[@"group"]=@"教育";
                else if([canonical hasPrefix:@"btv"]&&![canonical isEqualToString:@"btv1"])mut[@"group"]=@"地方";
                else mut[@"group"]=@"卫视";
            }
            [updatedChannels addObject:mut.copy];
        }else{
            [updatedChannels addObject:ch];
        }
    }
    self.allChannels=updatedChannels;
    [self bumpCatalogIndexVersion];
    [self.altSources removeAllObjects];
    for(NSDictionary *c in updatedChannels){
        NSString *url=c[@"remoteURL"],*gk=CCTVRouteGroupKey(c);
        if(!url.length||!gk.length)continue;
        if(!self.altSources[gk])self.altSources[gk]=[NSMutableArray array];
        if(![self.altSources[gk] containsObject:url])[self.altSources[gk] addObject:url];
    }
    [self applyFilter];
    NSDictionary *active=[self channelWithID:self.channelID];
    if(active)[self updatePlayerChannelLogoForChannel:active];
    if(self.firstRender)[self refreshNowNext];
    NSString *statusTarget=effectiveSource?:@"";
    [ProfileStore update:statusTarget values:@{@"status":[NSString stringWithFormat:@"已匹配 %lu 个官方台标与节目单",(unsigned long)matchedCount],@"updatedAt":@(NSDate.date.timeIntervalSince1970)}];
    [NSNotificationCenter.defaultCenter postNotificationName:ProfileStoreMetadataDidChangeNotification object:statusTarget];
    [self refreshConfigurationPage];
    [self log:@"智能台标与节目单归一匹配完成：识别 %lu 个官方电视台",(unsigned long)matchedCount];
}
- (void)handlePlayerChannelLogoTap {
    NSDictionary *active=[self channelWithID:self.channelID];
    if(!active&&self.channelID.length)active=@{@"id":self.channelID,@"name":self.channelName?:self.channelID,@"remoteURL":self.currentRemoteURL?:@""};
    if(!active)return;
    [self presentStationEnhancementSheetForChannel:active sourceView:self.playerChannelLogo];
}
- (void)presentStationEnhancementSheetForChannel:(NSDictionary *)channel sourceView:(UIView *)sourceView {
    if(![channel isKindOfClass:NSDictionary.class])return;
    NSString *cid=[channel[@"id"] isKindOfClass:NSString.class]?channel[@"id"]:@"";
    NSString *name=[channel[@"name"] isKindOfClass:NSString.class]?channel[@"name"]:(self.channelName?:cid);
    NSString *canonical=[ProfileStore canonicalStationIDForChannel:channel];
    NSDictionary *epg=cid.length?self.epgCache[cid]:nil;
    NSString *nowProgram=[epg[@"now"] isKindOfClass:NSString.class]&&[epg[@"now"] length]?epg[@"now"]:@"暂无实时节目单";
    NSString *nextProgram=[epg[@"next"] isKindOfClass:NSString.class]&&[epg[@"next"] length]?epg[@"next"]:nil;
    NSArray<NSDictionary *> *sameStationList=[self sameStationAlternateChannelsForChannel:channel];
    NSMutableString *summary=[NSMutableString stringWithFormat:@"正在播：%@",nowProgram];
    if(nextProgram.length)[summary appendFormat:@"\n稍后播：%@",nextProgram];
    if(canonical.length)[summary appendFormat:@"\n官方台号归一：%@",canonical.uppercaseString];
    if(sameStationList.count)[summary appendFormat:@" · 发现 %lu 个同台跨源频道",(unsigned long)sameStationList.count];
    __weak typeof(self) weakSelf=self;
    NSMutableArray<HostGlassSheetSection *> *sections=[NSMutableArray array];
    if(sameStationList.count){
        NSMutableArray<HostGlassSheetAction *> *altActions=[NSMutableArray array];
        for(NSDictionary *alt in sameStationList){
            NSString *altURL=[alt[@"remoteURL"] isKindOfClass:NSString.class]?alt[@"remoteURL"]:@"";
            NSString *sourceLabel=altURL.length?([NSURL URLWithString:altURL].host?:@"订阅源"):@"央视官方源";
            NSString *title=[NSString stringWithFormat:@"切换同台源 · %@ (%@)",alt[@"name"]?:name,sourceLabel];
            [altActions addObject:[HostGlassSheetAction actionWithTitle:title subtitle:nil value:sourceLabel icon:@"antenna.radiowaves.left.and.right" tint:HostAccent() destructive:NO selected:NO handler:^{[weakSelf selectChannel:alt];}]];
        }
        [sections addObject:[HostGlassSheetSection sectionWithTitle:@"同台跨源切换" actions:altActions]];
    }
    NSArray *owners=[ProfileStore subscriptionSourcesForChannel:channel];
    NSString *primarySource=([channel[@"remoteURL"] length]&&owners.count)?owners.firstObject:@"";
    BOOL cornerOn=[ProfileStore isPlayerCornerLogoEnabledForSource:primarySource];
    BOOL listLogoOn=[ProfileStore isChannelLogoEnabledForSource:primarySource];
    BOOL previewOn=[ProfileStore isChannelPreviewEnabledForSource:primarySource];
    BOOL telemetryOn=[ProfileStore isChannelTelemetryEnabledForSource:primarySource];
    NSArray<HostGlassSheetAction *> *toggleActions=@[
        [HostGlassSheetAction actionWithTitle:cornerOn?@"隐藏此资源播放器右上角台标":@"显示此资源播放器右上角台标" subtitle:nil value:cornerOn?@"已开启":@"已关闭" icon:cornerOn?@"eye.slash":@"eye" tint:HostAccent() destructive:NO selected:NO handler:^{[weakSelf applyResourceChannelLogoToggleForSource:primarySource enabled:!cornerOn cornerOnly:YES];}],
        [HostGlassSheetAction actionWithTitle:listLogoOn?@"关闭此资源全部台标显示":@"开启此资源全部台标显示" subtitle:nil value:listLogoOn?@"已开启":@"已关闭" icon:@"photo.on.rectangle" tint:UIColor.systemBlueColor destructive:NO selected:NO handler:^{[weakSelf applyResourceChannelLogoToggleForSource:primarySource enabled:!listLogoOn cornerOnly:NO];}],
        [HostGlassSheetAction actionWithTitle:previewOn?@"关闭此资源频道预览图":@"开启此资源频道预览图" subtitle:nil value:previewOn?@"已开启":@"已关闭" icon:@"rectangle.inset.filled.and.person.filled" tint:UIColor.systemTealColor destructive:NO selected:NO handler:^{[weakSelf applyResourcePreviewOrTelemetryToggleForSource:primarySource enabled:!previewOn isPreview:YES];}],
        [HostGlassSheetAction actionWithTitle:telemetryOn?@"关闭此资源速率与延迟显示":@"开启此资源速率与延迟显示" subtitle:nil value:telemetryOn?@"已开启":@"已关闭" icon:@"gauge.with.dots.needle.bottom.50percent" tint:UIColor.systemOrangeColor destructive:NO selected:NO handler:^{[weakSelf applyResourcePreviewOrTelemetryToggleForSource:primarySource enabled:!telemetryOn isPreview:NO];}]
    ];
    [sections addObject:[HostGlassSheetSection sectionWithTitle:@"台标与遥测显示" actions:toggleActions]];
    NSArray<HostGlassSheetAction *> *epgActions=@[
        [HostGlassSheetAction actionWithTitle:@"查看本台完整节目单（EPG）" subtitle:@"浏览频道今日预告与回看列表" value:nil icon:@"calendar.badge.clock" tint:UIColor.systemBlueColor destructive:NO selected:NO handler:^{[weakSelf openEPGforChannel:cid name:name];}],
        [HostGlassSheetAction actionWithTitle:@"智能匹配官方高清台标与 EPG" subtitle:@"为当前资源自动补全高清台标和节目单" value:nil icon:@"wand.and.stars" tint:HostAccent() destructive:NO selected:NO handler:^{[weakSelf matchOfficialStationLogosAndEPGForSource:primarySource];}]
    ];
    [sections addObject:[HostGlassSheetSection sectionWithTitle:@"节目单与台标匹配" actions:epgActions]];
    UIView *anchor=sourceView?:self.playerChannelLogo?:self.view;
    [HostGlassActionSheetViewController presentOn:self
                                            title:[NSString stringWithFormat:@"%@ · 电视台增强",name]
                                         subtitle:summary
                                        badgeText:canonical.length?canonical.uppercaseString:@"电视台增强"
                                       badgeColor:HostAccent()
                                         sections:sections
                                       sourceView:anchor];
}
@end
