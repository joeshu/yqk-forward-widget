#import "RootViewController_Internal.h"
#import "HostPerfMetrics.h"
#import "HostSyncRequest.h"

static const NSUInteger CCTVOfficialEPGMaximumBytes = 2 * 1024 * 1024;

@implementation RootViewController (EPG)

#pragma mark - EPG 缓存

- (NSString *)epgCachePath {
    NSString *dir = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    return [dir stringByAppendingPathComponent:@"epg-cache.json"];
}

- (void)loadEPGCache {
    NSString *path = [self epgCachePath];
    if (!path.length) return;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data.length) return;
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if (![json isKindOfClass:NSDictionary.class]) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            double now = NSDate.date.timeIntervalSince1970;
            [(NSDictionary *)json enumerateKeysAndObjectsUsingBlock:^(NSString *key, id obj, BOOL *stop) {
                if (![obj isKindOfClass:NSDictionary.class]) return;
                double ts = [obj[@"ts"] doubleValue];
                if (ts > 0 && ts <= now && now - ts < 6 * 3600 &&
                    [obj[@"now"] isKindOfClass:NSString.class] && !self.epgCache[key]) self.epgCache[key] = obj;
            }];
            [self trimEPGCache];
            [self log:@"EPG 缓存载入 %lu 条", (unsigned long)self.epgCache.count];
        });
    });
}

- (void)saveEPGCache {
    if(self.epgWriteScheduled)return;self.epgWriteScheduled=YES;__weak typeof(self) w=self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),dispatch_get_main_queue(), ^{
        w.epgWriteScheduled=NO;NSDictionary *snapshot=w.epgCache.copy;NSString *path=[w epgCachePath];if(!snapshot||!path.length)return;
        dispatch_async(w.epgDiskQueue, ^{NSData *data=[NSJSONSerialization dataWithJSONObject:snapshot options:0 error:NULL];[data writeToFile:path atomically:YES];});
    });
}

- (void)loadEPGForChannel:(NSString *)cid channel:(NSDictionary *)channel section:(NSIndexPath *)ip {
    if (!CCTVBoolPreference(@"autoLoadEPG",YES)) return;
    if(CACurrentMediaTime()<self.playbackPriorityUntil)return;
    if (!cid.length || self.epgCache[cid] || [self.epgInflight containsObject:cid]) return;
    // cellForRow 已持有该频道字典：直接复用，避免每次出现新 cell 都对
    // 全量频道做两次线性查找（约 2 万条时滚动掉帧）。
    if(!channel)channel=[self channelWithID:cid];NSString *xmlSource=[ProfileStore epgSourceForChannel:channel];
    if(xmlSource.length){NSArray *rows=[[XMLTVStore shared] cachedRowsForSource:xmlSource channel:[ProfileStore epgIDForChannel:channel]];[self cacheXMLRows:rows channel:cid];if(self.epgCache[cid])return;}
    if (self.epgInflight.count >= 3) return;
    NSString *epgCID=[self epgIDForChannel:channel];
    if(!epgCID.length)return;
    [self.epgInflight addObject:cid];
    NSString *url = [NSString stringWithFormat:@"https://api.cntv.cn/epg/get3D12HEPG?c=%@&serviceId=cbox",
                     [epgCID stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    req.timeoutInterval = 8;
    NSUInteger listGeneration=self.epgListGeneration;
    __weak typeof(self) weakSelf = self;
    __block __weak NSURLSessionDataTask *weakTask = nil;
    NSURLSessionDataTask *task = HostBoundedDataTask(req, CCTVOfficialEPGMaximumBytes, ^(NSData *data, NSURLResponse *r, NSError *e) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // An old cancelled request must not remove a newer task for the same channel.
            if (weakSelf.epgListTasks[cid] != weakTask) return;
            [weakSelf.epgListTasks removeObjectForKey:cid];
            [weakSelf.epgInflight removeObject:cid];
            if(listGeneration!=weakSelf.epgListGeneration)return;
            NSInteger status = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
            if (e || status < 200 || status >= 300 || !data.length) return;
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            NSArray *rows = [json isKindOfClass:NSDictionary.class] ? [(NSDictionary *)json objectForKey:@"EPG"] : nil;
            if (![rows isKindOfClass:NSArray.class]) return;
            double now = NSDate.date.timeIntervalSince1970;
            double programStart=0, programEnd=0;
            NSString *cur = nil, *nxt = nil;
            for (NSDictionary *row in rows) {
                if (![row isKindOfClass:NSDictionary.class]) continue;
                id startValue = row[@"startTime"], endValue = row[@"endTime"];
                if (![startValue respondsToSelector:@selector(doubleValue)] || ![endValue respondsToSelector:@selector(doubleValue)]) continue;
                double s0 = [startValue doubleValue], e0 = [endValue doubleValue];
                if (!isfinite(s0) || !isfinite(e0) || s0 <= 0 || e0 <= s0) continue;
                if (s0 > 1e11) s0 /= 1000; if (e0 > 1e11) e0 /= 1000;
                NSString *title=[row[@"title"] isKindOfClass:NSString.class]?row[@"title"]:nil;
                if (now >= s0 && now < e0) { cur = title; programStart=s0; programEnd=e0; }
                else if (s0 > now && !nxt) nxt = title;
            }
            if (cur || nxt) {
                weakSelf.epgCache[cid] = @{@"now": cur ?: @"", @"next": nxt ?: @"", @"ts": @(now), @"programStart":@(programStart), @"programEnd":@(programEnd)};
                [weakSelf saveEPGCache];
                [weakSelf reloadVisibleCatalogItemForChannelID:cid];
            }
        });
    });
    weakTask = task;
    self.epgListTasks[cid] = task;
    [task resume];
}

#pragma mark - 节目单

- (void)openEPG {
    if (!self.channelID.length) { [self log:@"请先选择频道"]; return; }
    [self openEPGforChannel:self.channelID name:self.channelName];
}

- (NSString *)epgIDForChannel:(NSDictionary *)ch {
    if(!ch)return nil;if(![ch[@"remoteURL"] length])return ch[@"id"];
    NSString *key=[[ProfileStore epgIDForChannel:ch] lowercaseString];NSDictionary *matched=key.length?[self channelWithID:key]:nil;if(matched&&![matched[@"remoteURL"] length])return key;
    NSString *canonical=[ProfileStore canonicalStationIDForChannel:ch];
    if(canonical.length){NSDictionary *nativeMatch=[self channelWithID:canonical];if(nativeMatch&&![nativeMatch[@"remoteURL"] length])return canonical;}
    [self ensureChannelLookupIndexes];
    NSString *tvgName=[ch[@"tvgName"] isKindOfClass:NSString.class]?ch[@"tvgName"]:@"";
    if(tvgName.length&&self.nativeIDIndexByName[tvgName])return self.nativeIDIndexByName[tvgName];
    NSString *chName=[ch[@"name"] isKindOfClass:NSString.class]?ch[@"name"]:@"";
    if(chName.length&&self.nativeIDIndexByName[chName])return self.nativeIDIndexByName[chName];
    return nil;
}
- (void)openEPGforChannel:(NSString *)cid name:(NSString *)name {
    [self.navigationController pushViewController:[self epgPageForChannel:cid name:name] animated:YES];
}

- (void)restartEPGTimer {
    self.epgRefreshDesired=CCTVBoolPreference(@"autoLoadEPG",YES);
    if (!self.epgRefreshDesired || UIApplication.sharedApplication.applicationState!=UIApplicationStateActive || CACurrentMediaTime()<self.playbackPriorityUntil) { [self.epgTimer invalidate]; self.epgTimer=nil; return; }
    [self.epgTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.epgTimer = [NSTimer scheduledTimerWithTimeInterval:60 repeats:YES block:^(NSTimer *timer) {
        RootViewController *strongSelf = weakSelf;
        if (!strongSelf) { [timer invalidate]; return; }
        [strongSelf refreshNowNext];
    }];
    self.epgTimer.tolerance = 3.0;
}

- (void)refreshNowNext {
    if(!CCTVBoolPreference(@"autoLoadEPG",YES)||!self.firstRender)return;
    NSDictionary *channel=[self channelWithID:self.channelID];NSString *source=[ProfileStore epgSourceForChannel:channel];
    if(!source.length){[self refreshOfficialNowNext];return;}
    NSString *cid=self.channelID;NSUInteger epgGeneration=self.playbackGeneration;__weak typeof(self) w=self;
    [[XMLTVStore shared] loadSource:source channel:[ProfileStore epgIDForChannel:channel] force:NO completion:^(NSArray *rows,NSError *error){
        if(epgGeneration!=w.playbackGeneration||![w.channelID isEqualToString:cid])return;
        if(rows.count){[w cacheXMLRows:rows channel:cid];[w saveEPGCache];[w reloadVisibleCatalogItemForChannelID:cid];}
        else if(error.code!=NSURLErrorCancelled)[w refreshOfficialNowNext];
    }];
}
- (void)refreshOfficialNowNext {
    if (!CCTVBoolPreference(@"autoLoadEPG",YES)||UIApplication.sharedApplication.applicationState!=UIApplicationStateActive||CACurrentMediaTime()<self.playbackPriorityUntil) return;
    NSString *cid = self.channelID;
    if (!cid.length) return;
    self.epgChannel = cid;
    NSDictionary *cached = self.epgCache[cid];
    if (!self.nativeTimeShiftActive && !self.remoteCatchupActive && cached && [cached[@"ts"] doubleValue] <= NSDate.date.timeIntervalSince1970 &&
        NSDate.date.timeIntervalSince1970 - [cached[@"ts"] doubleValue] < 6 * 3600) {
        NSMutableArray *cachedParts = [NSMutableArray array];
        if ([cached[@"now"] length]) [cachedParts addObject:[NSString stringWithFormat:@"正在播：%@", cached[@"now"]]];
        if ([cached[@"next"] length]) [cachedParts addObject:[NSString stringWithFormat:@"接下来：%@", cached[@"next"]]];
        if (cachedParts.count) { HostClearVideoOverlayGlassContainer(self.infoLabel); self.infoLabel.text = [cachedParts componentsJoinedByString:@"  "]; }
    }
    NSString *officialID=[self epgIDForChannel:[self channelWithID:cid]];if(!officialID.length)return;
    NSUInteger epgGeneration = self.playbackGeneration;
    NSUInteger requestGeneration=++self.officialEPGRequestGeneration;
    NSString *url = [NSString stringWithFormat:@"https://api.cntv.cn/epg/get3D12HEPG?c=%@&serviceId=cbox",
                     [officialID stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    req.timeoutInterval = 8;

    __weak typeof(self) weakSelf = self;
    [self.epgTask cancel];
    self.epgTask = HostBoundedDataTask(req, CCTVOfficialEPGMaximumBytes, ^(NSData *data, NSURLResponse *r, NSError *e) {
        NSInteger status = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
        if (e || status < 200 || status >= 300 || !data.length) return;
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if (![json isKindOfClass:NSDictionary.class]) return;
        NSArray *rows = [(NSDictionary *)json objectForKey:@"EPG"];
        if (![rows isKindOfClass:NSArray.class]) return;
        double now = NSDate.date.timeIntervalSince1970;
        double programStart=0, programEnd=0;
        NSString *cur = nil, *next = nil;
        for (NSDictionary *row in rows) {
            if (![row isKindOfClass:NSDictionary.class]) continue;
            id startValue = row[@"startTime"], endValue = row[@"endTime"];
            if (![startValue respondsToSelector:@selector(doubleValue)] || ![endValue respondsToSelector:@selector(doubleValue)]) continue;
            double s0 = [startValue doubleValue], e0 = [endValue doubleValue];
            if (!isfinite(s0) || !isfinite(e0) || s0 <= 0 || e0 <= s0) continue;
            if (s0 > 1e11) s0 /= 1000; if (e0 > 1e11) e0 /= 1000;
            NSString *title=[row[@"title"] isKindOfClass:NSString.class]?row[@"title"]:nil;
            if (now >= s0 && now < e0) { cur = title; programStart=s0; programEnd=e0; }
            else if (s0 > now && !next) next = title;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![weakSelf.epgChannel isEqualToString:cid] || requestGeneration!=weakSelf.officialEPGRequestGeneration || epgGeneration != weakSelf.playbackGeneration ||
                ![weakSelf.channelID isEqualToString:cid]) return;
            if (cur || next) {
                weakSelf.epgCache[cid] = @{@"now": cur ?: @"", @"next": next ?: @"", @"ts": @(now), @"programStart":@(programStart), @"programEnd":@(programEnd)};
                [weakSelf trimEPGCache];
                [weakSelf saveEPGCache];
                [weakSelf reloadVisibleCatalogItemForChannelID:cid];
            }
            if (!weakSelf.nativeTimeShiftActive && !weakSelf.remoteCatchupActive) {
                NSMutableArray *parts = [NSMutableArray array];
                if (cur) [parts addObject:[NSString stringWithFormat:@"正在播：%@", cur]];
                if (next) [parts addObject:[NSString stringWithFormat:@"接下来：%@", next]];
                if (parts.count) { HostClearVideoOverlayGlassContainer(weakSelf.infoLabel); weakSelf.infoLabel.text = [parts componentsJoinedByString:@"  "]; }
            }
        });
    });
    [self.epgTask resume];
}

- (BOOL)startRemoteCatchupForChannel:(NSDictionary *)channel program:(NSDictionary *)program start:(NSTimeInterval)start end:(NSTimeInterval)end {
    NSDictionary *catchupRow=[self catchupChannelForChannel:channel];
    if(![catchupRow[@"catchupSource"] isKindOfClass:NSString.class]||![catchupRow[@"catchupSource"] length])return NO;
    M3UChannel *catchup=[M3UChannel new];
    catchup.url=catchupRow[@"remoteURL"]?:channel[@"remoteURL"];
    catchup.catchupSource=catchupRow[@"catchupSource"];
    catchup.catchupMode=catchupRow[@"catchupMode"]?:@"default";
    catchup.catchupDays=[catchupRow[@"catchupDays"] doubleValue];
    catchup.tvgShift=[catchupRow[@"tvgShift"] doubleValue];
    NSURL *url=[catchup catchupURLForStart:[NSDate dateWithTimeIntervalSince1970:start] end:[NSDate dateWithTimeIntervalSince1970:end]];
    if(!url)return NO;
    NSDictionary *liveBase=([self.activeCatchupLiveChannel[@"id"] isEqualToString:channel[@"id"]] && self.activeCatchupLiveChannel)?self.activeCatchupLiveChannel:channel;
    NSMutableDictionary *replay=[(liveBase?:channel) mutableCopy];
    NSString *originURL=catchupRow[@"remoteURL"]?:channel[@"remoteURL"]?:@"";
    NSDictionary *originHeaders=[catchupRow[@"headers"] isKindOfClass:NSDictionary.class]?catchupRow[@"headers"]:([channel[@"headers"] isKindOfClass:NSDictionary.class]?channel[@"headers"]:nil);
    replay[@"remoteURL"]=url.absoluteString;
    replay[@"headers"]=MediaPlaybackHeadersScopedToURL(originHeaders,[NSURL URLWithString:originURL],url);
    replay[@"catchupReplay"]=@YES;
    NSString *progTitle=[program[@"title"] isKindOfClass:NSString.class]&&[program[@"title"] length]?program[@"title"]:@"节目回看";
    [self.timeshiftController cancel];
    self.nativeTimeShiftActive=NO;
    self.nativeTransitionKind=nil;
    self.activeCatchupLiveChannel=liveBase;
    self.remoteCatchupActive=YES;
    self.activeCatchupProgramTitle=progTitle;
    self.activeCatchupStart=start;
    self.activeCatchupEnd=end;
    [self playRemote:replay];
    self.routeName=@"回看";
    self.titleLabel.text=[NSString stringWithFormat:@"%@ · 回看",self.channelName?:@"频道"];
    self.titleLabel.hidden=NO;
    self.infoLabel.text=[NSString stringWithFormat:@"回看中 · %@（点更多可返回直播）",progTitle];
    self.infoLabel.hidden=NO;
    HostStyleVideoOverlayGlassContainerWithTint(self.infoLabel,kHostRadiusChip,[UIColor.systemOrangeColor colorWithAlphaComponent:0.32]);
    self.playerTopScrim.hidden=NO;
    [self log:@"已开启订阅回看：%@ · %@",self.channelName?:@"",progTitle];
    return YES;
}
- (nullable NSDictionary *)nextUntriedAlternateCatchupChannel {
    if(!self.remoteCatchupActive || self.activeCatchupStart<=0 || self.remoteAttemptedURLs.count>=4)return nil;
    NSSet *disabled=[NSSet setWithArray:[NSUserDefaults.standardUserDefaults arrayForKey:@"disabledSubscriptions"]?:@[]];
    NSDictionary *baseChannel=self.activeCatchupLiveChannel ?: [self channelWithID:self.channelID] ?: @{@"id":self.channelID?:@""};
    NSString *activeCanonical=CCTVRouteGroupKey(baseChannel);
    NSTimeInterval endTime=self.activeCatchupEnd>self.activeCatchupStart?self.activeCatchupEnd:NSDate.date.timeIntervalSince1970;
    for (NSDictionary *channel in self.allChannels) {
        NSString *candCanonical=CCTVRouteGroupKey(channel);
        if(!activeCanonical.length||![activeCanonical isEqualToString:candCanonical])continue;
        if(![channel[@"catchupSource"] isKindOfClass:NSString.class]||![channel[@"catchupSource"] length])continue;
        NSMutableSet *owners=[NSMutableSet setWithArray:CCTVStringArrayValue(channel[@"subscriptionSources"])];[owners minusSet:disabled];
        if(!owners.count)continue;
        M3UChannel *catchup=[M3UChannel new];
        catchup.url=channel[@"remoteURL"];catchup.catchupSource=channel[@"catchupSource"];
        catchup.catchupMode=channel[@"catchupMode"]?:@"default";catchup.catchupDays=[channel[@"catchupDays"] doubleValue];catchup.tvgShift=[channel[@"tvgShift"] doubleValue];
        NSURL *replayURL=[catchup catchupURLForStart:[NSDate dateWithTimeIntervalSince1970:self.activeCatchupStart] end:[NSDate dateWithTimeIntervalSince1970:endTime]];
        NSString *key=[self stableURLKey:replayURL.absoluteString];
        if(!key.length||[self.remoteAttemptedURLs containsObject:key])continue;
        NSMutableDictionary *replay=[channel mutableCopy];
        replay[@"remoteURL"]=replayURL.absoluteString;
        NSDictionary *originHeaders=[channel[@"headers"] isKindOfClass:NSDictionary.class]?channel[@"headers"]:nil;
        replay[@"headers"]=MediaPlaybackHeadersScopedToURL(originHeaders,[NSURL URLWithString:channel[@"remoteURL"]?:@""],replayURL);
        replay[@"catchupReplay"]=@YES;
        return replay.copy;
    }
    return nil;
}
- (EPGViewController *)epgPageForChannel:(NSString *)cid name:(NSString *)name {
    NSDictionary *channel=[self channelWithID:cid]?:@{@"id":cid?:@"",@"name":name?:@"节目单"};
    EPGViewController *page=[[EPGViewController alloc] initWithChannel:channel officialID:[self epgIDForChannel:channel]?:@""];
    if([cid isEqualToString:self.channelID] && [self isCatchupOrTimeshiftActive]){
        page.activeReplayStart=self.remoteCatchupActive?self.activeCatchupStart:self.timeshiftController.seekStart;
        __weak typeof(self) weakSelf=self;
        page.onReturnToLive=^{
            RootViewController *owner=weakSelf;if(!owner)return;
            [owner.navigationController popToViewController:owner animated:YES];
            [owner returnToLivePlayback];
        };
    }
    if(![channel[@"remoteURL"] length] && ![ProfileStore isHTTP:cid]){
        __weak typeof(self) weakSelf=self;
        page.onReplay=^(NSDictionary *program){
            RootViewController *owner=weakSelf;if(!owner||!cid.length)return;
            owner.livePlaybackSuspendedForNavigation=NO;owner.nativeUserPaused=NO;owner.liveMiniPlayerBar.hidden=YES;
            [owner.navigationController popToViewController:owner animated:YES];
            owner.playerTabs.selectedSegmentIndex=1;[owner selectPlayerPanel];
            double start=[program[@"start"] doubleValue];
            double end=[program[@"liveRestart"] boolValue]?0.0:[program[@"end"] doubleValue];
            if(![owner.channelID isEqualToString:cid] || !owner.currentPlayer || owner.avPlayer || (!owner.firstRender && !owner.nativeTimeShiftActive && !owner.nativeTransitionKind.length)){
                owner.pendingNativeReplayProgram=@{@"channelID":cid?:@"",@"start":@(start),@"end":@(end),@"title":([program[@"title"] isKindOfClass:NSString.class]?program[@"title"]:@"")};
                if(channel&&(![owner.channelID isEqualToString:cid] || !owner.currentPlayer || owner.avPlayer))[owner selectChannel:channel];
                return;
            }
            owner.activeCatchupProgramTitle=[program[@"title"] isKindOfClass:NSString.class]?program[@"title"]:nil;
            owner.activeCatchupStart=start;
            owner.activeCatchupEnd=[program[@"end"] doubleValue];
            [owner seekNativeStart:start end:end];
        };
    }
    NSDictionary *catchupRow=[self catchupChannelForChannel:channel];
    if([catchupRow[@"catchupSource"] isKindOfClass:NSString.class]&&[catchupRow[@"catchupSource"] length]){
        M3UChannel *catchup=[M3UChannel new];catchup.url=catchupRow[@"remoteURL"]?:channel[@"remoteURL"];catchup.catchupSource=catchupRow[@"catchupSource"];catchup.catchupMode=catchupRow[@"catchupMode"]?:@"default";catchup.catchupDays=[catchupRow[@"catchupDays"] doubleValue];catchup.tvgShift=[catchupRow[@"tvgShift"] doubleValue];
        page.catchupDays=(NSInteger)llround(catchup.catchupDays);
        page.canReplay=^BOOL(NSDictionary *program){return [catchup catchupURLForStart:[NSDate dateWithTimeIntervalSince1970:[program[@"start"] doubleValue]] end:[NSDate dateWithTimeIntervalSince1970:[program[@"end"] doubleValue]]]!=nil;};
        __weak typeof(self) weakSelf=self;
        page.onReplay=^(NSDictionary *program){
            RootViewController *owner=weakSelf;if(!owner)return;
            owner.livePlaybackSuspendedForNavigation=NO;owner.nativeUserPaused=NO;owner.liveMiniPlayerBar.hidden=YES;
            NSTimeInterval now=NSDate.date.timeIntervalSince1970;
            double start=[program[@"start"] doubleValue],rawEnd=[program[@"end"] doubleValue];
            double end=([program[@"liveRestart"] boolValue]||rawEnd<=0||rawEnd>now)?now:rawEnd;
            NSURL *url=[catchup catchupURLForStart:[NSDate dateWithTimeIntervalSince1970:start] end:[NSDate dateWithTimeIntervalSince1970:end]];
            if(!url)return;
            [owner.navigationController popToViewController:owner animated:YES];
            owner.playerTabs.selectedSegmentIndex=1;[owner selectPlayerPanel];
            [owner startRemoteCatchupForChannel:channel program:program start:start end:end];
        };
    } else if ([channel[@"remoteURL"] length]) {
        NSDictionary *nativeFallback=[self nativeFallbackChannelForChannel:channel];
        NSString *nativeID=[nativeFallback[@"id"] isKindOfClass:NSString.class]?nativeFallback[@"id"]:@"";
        if(nativeFallback && nativeID.length){
            __weak typeof(self) weakSelf=self;
            page.onReplay=^(NSDictionary *program){
                RootViewController *owner=weakSelf;if(!owner)return;
                [owner.navigationController popToViewController:owner animated:YES];
                owner.playerTabs.selectedSegmentIndex=1;[owner selectPlayerPanel];
                double start=[program[@"start"] doubleValue];
                double end=[program[@"liveRestart"] boolValue]?0.0:[program[@"end"] doubleValue];
                owner.pendingNativeReplayProgram=@{@"channelID":nativeID,@"start":@(start),@"end":@(end),@"title":([program[@"title"] isKindOfClass:NSString.class]?program[@"title"]:@"")};
                [owner playChannel:nativeFallback route:nil];
            };
        }
    }
    return page;
}
- (void)cacheXMLRows:(NSArray *)rows channel:(NSString *)cid {
    NSTimeInterval now=NSDate.date.timeIntervalSince1970;double programStart=0, programEnd=0;
    NSString *current=nil,*next=nil;for(NSDictionary *r in rows){if(![r isKindOfClass:NSDictionary.class])continue;double start=[r[@"start"] doubleValue],end=[r[@"end"] doubleValue];NSString *title=[r[@"title"] isKindOfClass:NSString.class]?r[@"title"]:nil;if(now>=start&&now<end){current=title;programStart=start;programEnd=end;}else if(start>now&&!next)next=title;}
    if(current||next){self.epgCache[cid]=@{@"now":current?:@"",@"next":next?:@"",@"ts":@(now),@"programStart":@(programStart),@"programEnd":@(programEnd)};[self trimEPGCache];}
}
- (void)trimEPGCache {
    // EPG 缓存无上限会随频道浏览持续增长；保留最近的 128 条，按 ts 淘汰最旧。
    while(self.epgCache.count>128){
        NSString *oldest=nil;NSTimeInterval oldestTS=DBL_MAX;
        for(NSString *key in self.epgCache){NSTimeInterval ts=[self.epgCache[key][@"ts"] doubleValue];if(ts<oldestTS){oldestTS=ts;oldest=key;}}
        if(!oldest.length)break;
        [self.epgCache removeObjectForKey:oldest];
    }
}

#pragma mark - 首屏后启动任务

/// 首屏（根页面首次 viewDidAppear）之后延后执行的启动任务；只执行一次。
/// 这些任务原先在 viewDidLoad / loadChannels 中同步触发，功能保持不变，只改变时机。
- (void)schedulePostFirstScreenStartupTasks {
    __weak typeof(self) weakSelf=self;
    NSTimeInterval scheduledAt=CACurrentMediaTime();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(0.8*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
        RootViewController *owner=weakSelf;
        if(!owner)return;
        NSTimeInterval startedAt=CACurrentMediaTime();
        // 1) 插件运行时：回收上次未清理的 Python 会话面包屑（仅处理旧进程记录，与新会话无竞争）。
        [PyHost recoverInterruptedPythonSessions];
        // 2) EPG：载入磁盘上的“正在播出/下一档”缓存；不会覆盖首屏后已拉取到的新数据。
        NSUInteger epgBefore=owner.epgCache.count;
        [owner loadEPGCache];
        if(owner.epgCache.count!=epgBefore&&owner.activeTab<2)[owner reloadActiveCatalogView];
        // 3) 内置影视/插件资源注册（内部再转后台队列）。
        [owner installBundledMediaResourcesIfNeeded];
        [HostPerfMetrics.shared recordMark:@"perf_deferred_startup_tasks" fields:@{
            @"delay_ms":@((NSInteger)((startedAt-scheduledAt)*1000)),
            @"main_thread_cost_ms":@((NSInteger)((CACurrentMediaTime()-startedAt)*1000)),
            @"tasks":@[@"python_session_recovery",@"epg_cache_load",@"bundled_media_resources"]
        }];
    });
}

@end
