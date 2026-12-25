// MediaPlaybackSettingsCoordinator.m
//
// 播放设置菜单协调器实现（阶段 B-P1）。逻辑逐行自 MediaPlaybackViewController 迁出，
// 仅把对宿主状态/控件的访问改为经 self.owner；引擎作用类操作经 owner 回调以保持
// 状态机/路由层不被触碰。accessibilityIdentifier 与菜单 identifier 全部保留。
// 为保持与既有源码契约测试一致，菜单构建体沿用原始紧凑写法（if(!x)return nil;）。
#import "MediaPlaybackSettingsCoordinator.h"
#import "HostDLNACastManager.h"
#import "MediaPlaybackFullscreenHost.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

@interface MediaMPVSubtitlePickerBridge : NSObject <UIDocumentPickerDelegate>
@property (nonatomic, copy) void (^onPickURL)(NSURL *url);
@property (nonatomic, copy) dispatch_block_t onFinish;
@end
@implementation MediaMPVSubtitlePickerBridge
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (url && self.onPickURL) self.onPickURL(url);
    if (self.onFinish) self.onFinish();
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    if (self.onFinish) self.onFinish();
}
@end
#import "MediaPlaybackViewController.h"
#import "MediaPlaybackCicadaAdapter.h"
#import "MediaPlaybackMPVAdapter.h"
#import "CCTVPlaybackEngineProtocol.h"
#import "RuntimeDiagnostics.h"
#import "MediaPlaybackStateStore.h"
#import <AVKit/AVKit.h>

@interface MediaPlaybackSettingsCoordinator ()
@end

@interface MediaPlaybackSettingsCoordinator ()
@property (nonatomic, strong, nullable) MediaMPVSubtitlePickerBridge *subtitlePickerBridge;
@property (nonatomic, strong, nullable) NSURL *activeSecurityScopedSubtitleURL;
- (void)presentMPVSubtitlePickerForAdapter:(MediaPlaybackMPVAdapter *)mpv;
@end

@implementation MediaPlaybackSettingsCoordinator

- (void)presentMPVSubtitlePickerForAdapter:(nullable MediaPlaybackMPVAdapter *)mpv {
    UIViewController *presenter = [self.owner isKindOfClass:UIViewController.class] ? (UIViewController *)self.owner : nil;
    while (presenter.presentedViewController && !presenter.presentedViewController.isBeingDismissed) {
        presenter = presenter.presentedViewController;
    }
    if (!presenter) return;
    NSMutableArray<UTType *> *types = [NSMutableArray array];
    for (NSString *ext in @[@"srt", @"ass", @"ssa", @"vtt"]) {
        UTType *t = [UTType typeWithFilenameExtension:ext];
        if (t) [types addObject:t];
    }
    if (!types.count) [types addObject:UTTypePlainText];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:NO];
    picker.allowsMultipleSelection = NO;
    MediaMPVSubtitlePickerBridge *bridge = [MediaMPVSubtitlePickerBridge new];
    __weak typeof(self) weakSelf = self;
    __weak MediaPlaybackMPVAdapter *weakMPV = mpv;
    bridge.onPickURL = ^(NSURL *url) {
        MediaPlaybackSettingsCoordinator *owner = weakSelf;
        if (!owner || !url) return;
        if (owner.activeSecurityScopedSubtitleURL) {
            [owner.activeSecurityScopedSubtitleURL stopAccessingSecurityScopedResource];
            owner.activeSecurityScopedSubtitleURL = nil;
        }
        if ([url startAccessingSecurityScopedResource]) {
            owner.activeSecurityScopedSubtitleURL = url;
        }
        MediaPlaybackMPVAdapter *adapter = weakMPV;
        if (adapter) {
            BOOL ok = [adapter addExternalSubtitleURL:url];
            [owner.owner showGestureFeedback:ok ? @"已加载外挂字幕" : @"外挂字幕加载失败"];
        } else {
            [owner.owner ensureSubtitleOverlayInstalled];
            [owner.owner.subtitleOverlay loadSubtitleURL:url headers:nil completion:^(BOOL loaded, NSUInteger cueCount) {
                [owner.owner showGestureFeedback:loaded ? [NSString stringWithFormat:@"已加载外挂字幕（%lu 条）", (unsigned long)cueCount] : @"外挂字幕加载失败"];
            }];
        }
        [owner refreshMenus];
    };
    bridge.onFinish = ^{
        weakSelf.subtitlePickerBridge = nil;
    };
    self.subtitlePickerBridge = bridge;
    picker.delegate = bridge;
    [presenter presentViewController:picker animated:YES completion:nil];
}

- (void)dealloc {
    if (self.activeSecurityScopedSubtitleURL) {
        [self.activeSecurityScopedSubtitleURL stopAccessingSecurityScopedResource];
        self.activeSecurityScopedSubtitleURL = nil;
    }
}

- (instancetype)initWithOwner:(id<MediaPlaybackSettingsCoordinatorOwner>)owner {
    if ((self=[super init])){_owner=owner;} return self;
}

- (void)refreshMenus {
    id<MediaPlaybackSettingsCoordinatorOwner> owner=self.owner;
    if(!owner)return;
    owner.playbackOptionsItem.menu=[self playbackOptionsMenu];
}

#pragma mark - 睡眠定时

- (void)invalidateSleepTimer {
    [self.mediaSleepTimer invalidate];self.mediaSleepTimer=nil;self.mediaSleepMinutes=0;
}

- (void)configureMediaSleepTimerMinutes:(NSInteger)minutes {
    [self.mediaSleepTimer invalidate];self.mediaSleepTimer=nil;self.mediaSleepMinutes=minutes;
    id<MediaPlaybackSettingsCoordinatorOwner> owner=self.owner;
    if(minutes<=0){[owner showGestureFeedback:@"已关闭睡眠定时"];[self refreshMenus];return;}
    __weak typeof(self) weakSelf=self;
    self.mediaSleepTimer=[NSTimer timerWithTimeInterval:minutes*60.0 repeats:NO block:^(__unused NSTimer *t){
        MediaPlaybackSettingsCoordinator *coordinator=weakSelf;if(!coordinator)return;
        id<MediaPlaybackSettingsCoordinatorOwner> host=coordinator.owner;if(!host)return;
        coordinator.mediaSleepTimer=nil;coordinator.mediaSleepMinutes=0;
        [host pauseActiveEngine];host.status.text=@"已按睡眠定时自动暂停播放";[host showGestureFeedback:@"睡眠定时已到 · 已暂停"];
        [coordinator refreshMenus];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.mediaSleepTimer forMode:NSRunLoopCommonModes];
    [owner showGestureFeedback:[NSString stringWithFormat:@"%ld 分钟后自动暂停",(long)minutes]];
    [self refreshMenus];
}

- (UIMenu *)playbackSleepTimerMenu {
    __weak typeof(self) weakSelf=self;NSMutableArray *items=[NSMutableArray array];
    for(NSNumber *candidate in @[@0,@15,@30,@60]){
        NSInteger mins=candidate.integerValue;NSString *title=mins==0?@"关闭定时":[NSString stringWithFormat:@"%ld 分钟后暂停",(long)mins];
        UIAction *act=[UIAction actionWithTitle:title image:nil identifier:nil handler:^(__unused UIAction *a){[weakSelf.owner configureMediaSleepTimerMinutes:mins];}];
        act.state=(self.mediaSleepMinutes==mins)?UIMenuElementStateOn:UIMenuElementStateOff;
        [items addObject:act];
    }
    UIMenu *menu=[UIMenu menuWithTitle:@"睡眠定时" image:[UIImage systemImageNamed:@"moon.zzz"] identifier:nil options:0 children:items];
    menu.subtitle=self.mediaSleepMinutes>0?[NSString stringWithFormat:@"%ld 分钟后暂停",(long)self.mediaSleepMinutes]:@"已关闭";
    return menu;
}

#pragma mark - 轨道选择（音轨 / 字幕）

// T09：菜单会话守卫——菜单构建时抓取会话快照，点选时校验；会话已变
// （换集/换线/换引擎/换 item）则拒绝过期动作并刷新菜单。
- (BOOL)menuSessionChangedSinceAdapter:(nullable id)builtAdapter item:(nullable AVPlayerItem *)builtItem episode:(NSInteger)builtEpisode line:(NSInteger)builtLine {
    id<MediaPlaybackSettingsCoordinatorOwner> host=self.owner;
    if(!host)return YES;
    if(host.episodeIndex!=builtEpisode||host.lineIndex!=builtLine)return YES;
    if(builtAdapter&&host.cicadaAdapter!=(id)builtAdapter)return YES;
    if(builtItem&&host.player.currentItem!=builtItem)return YES;
    return NO;
}

- (void)refuseStaleMenuAction {
    id<MediaPlaybackSettingsCoordinatorOwner> host=self.owner;
    if(!host)return;
    host.status.text=@"已切换剧集或线路，菜单已过期";
    [self refreshMenus];
}

// T09：切换验证——重查轨道列表确认目标轨道当前已选中（MPV 的 selected
// 是引擎同步值）；Cicada 不暴露选中状态时一律返回 NO（未确认）。
- (BOOL)verifyTrackSelectionForAdapter:(id<CCTVPlaybackEngine>)adapter index:(NSInteger)index kind:(NSString *)kind {
    if(![adapter respondsToSelector:@selector(availableTracks)])return NO;
    for(NSDictionary *track in [adapter availableTracks]){
        if(![track[@"type"] isEqual:kind])continue;
        if([track[@"index"] integerValue]!=index)continue;
        return [track[@"selected"] isEqual:@(YES)];
    }
    return NO;
}

- (BOOL)verifyTrackOffForAdapter:(id<CCTVPlaybackEngine>)adapter kind:(NSString *)kind {
    if(![adapter respondsToSelector:@selector(availableTracks)])return NO;
    for(NSDictionary *track in [adapter availableTracks]){
        if(![track[@"type"] isEqual:kind])continue;
        if([track[@"selected"] isEqual:@(YES)])return NO;
    }
    return YES;
}

// 字幕/音轨子菜单：优先用宿主提供的版本（1.67 契约，宿主经通用轨道构建器生成），
// 宿主未提供（无轨道返回 nil）时直接用通用轨道构建器再建一次。
- (nullable UIMenu *)subtitleSelectionMenu {UIMenu *menu=[self.owner subtitleSelectionMenu];return menu?:[self mediaSelectionMenuForCharacteristic:AVMediaCharacteristicLegible title:@"字幕"];}
- (nullable UIMenu *)audioSelectionMenu {UIMenu *menu=[self.owner audioSelectionMenu];return menu?:[self mediaSelectionMenuForCharacteristic:AVMediaCharacteristicAudible title:@"音轨"];}

- (nullable UIMenu *)mediaSelectionMenuForCharacteristic:(AVMediaCharacteristic)characteristic title:(NSString *)title {
    BOOL isAudio=[characteristic isEqual:AVMediaCharacteristicAudible];
    UIImage *icon=[UIImage systemImageNamed:isAudio?@"waveform":@"captions.bubble"];
    NSString *kind=isAudio?@"audio":@"subtitle";__weak typeof(self) weakSelf=self;
    id<MediaPlaybackSettingsCoordinatorOwner> owner=self.owner;
    if(!owner)return nil;
    // 协议将 availableTracks / canSelectTracks / selectTrackWithIndex: 标记为 @optional；
    // 经 respondsToSelector 安全调用，引擎未实现或无轨道时不显示该子菜单（P5 契约）。
    id<CCTVPlaybackEngine> adapter=(id<CCTVPlaybackEngine>)owner.cicadaAdapter;
    if(adapter){
        if(![adapter respondsToSelector:@selector(availableTracks)])return nil;
        BOOL canSelect=[adapter respondsToSelector:@selector(canSelectTracks)]&&[adapter canSelectTracks];
        if(!canSelect)return nil;
        // T09：抓取菜单构建时的会话快照；点选时校验，换集/换线/换引擎后
        // 拒绝过期动作（旧 index 不得作用于新 adapter），并刷新菜单。
        id<CCTVPlaybackEngine> builtAdapter=adapter;
        NSInteger builtEpisode=owner.episodeIndex;
        NSInteger builtLine=owner.lineIndex;
        NSArray<NSDictionary *> *tracks=[adapter availableTracks];
        // T09：当前选中只认引擎真实上报的 selected=YES（MPV）；全部是
        // @"unknown"（Cicada）时选中状态未知，不标当前、不提供关闭项。
        BOOL selectionKnown=NO;NSString *currentName=nil;NSUInteger kindTrackCount=0;
        for(NSDictionary *t in tracks){
            if(![t[@"type"] isEqual:kind])continue;
            kindTrackCount++;
            if([t[@"selected"] isKindOfClass:NSNumber.class]){selectionKnown=YES;if([t[@"selected"] boolValue])currentName=[t[@"name"] isKindOfClass:NSString.class]?t[@"name"]:[NSString stringWithFormat:@"%@ %ld",kind,(long)[t[@"index"] integerValue]];}
        }
        NSMutableArray *actions=[NSMutableArray array];
        if(selectionKnown){
            // 关闭项：MPV 关闭哨兵（音频 0、字幕 10000）；选中状态已知时才提供。
            NSInteger offIndex=[kind isEqualToString:@"audio"]?0:10000;
            BOOL currentIsOff=!currentName;
            UIAction *off=[UIAction actionWithTitle:@"关闭" image:nil identifier:nil handler:^(UIAction *action){MediaPlaybackSettingsCoordinator *coordinator=weakSelf;if(!coordinator)return;id<MediaPlaybackSettingsCoordinatorOwner> host=coordinator.owner;if(!host)return;if([coordinator menuSessionChangedSinceAdapter:builtAdapter item:nil episode:builtEpisode line:builtLine]){[coordinator refuseStaleMenuAction];return;}id<CCTVPlaybackEngine> current=(id<CCTVPlaybackEngine>)host.cicadaAdapter;BOOL ok=current&&[current respondsToSelector:@selector(selectTrackWithIndex:)]&&[current selectTrackWithIndex:offIndex];BOOL verified=ok&&[coordinator verifyTrackOffForAdapter:current kind:kind];[RuntimeDiagnostics.shared recordEvent:@"playback_track_selected" category:@"playback" fields:@{@"track_kind":kind,@"track_index":@(-1),@"track_name":@"off",@"engine_selectable":@(canSelect),@"selection_succeeded":@(ok),@"selection_verified":@(verified),@"correlation_id":host.diagnosticTraceID?:@"",@"line_index":@(host.lineIndex),@"episode_index":@(host.episodeIndex)}];if(!ok)host.status.text=@"当前引擎未能切换轨道";else if(!verified)host.status.text=@"已发送切换请求，尚未确认是否切换";[coordinator refreshMenus];}];
            off.state=currentIsOff?UIMenuElementStateOn:UIMenuElementStateOff;
            [actions addObject:off];
        }
        for(NSDictionary *track in tracks){
            if(![track[@"type"] isEqual:kind])continue;
            NSInteger index=[track[@"index"] integerValue];
            NSString *trackName=[track[@"name"] isKindOfClass:NSString.class]?track[@"name"]:[NSString stringWithFormat:@"%@ %ld",kind,(long)index];
            BOOL isCurrent=[track[@"selected"] isEqual:@(YES)];
            UIAction *trackAct=[UIAction actionWithTitle:trackName image:nil identifier:nil handler:^(UIAction *action){MediaPlaybackSettingsCoordinator *coordinator=weakSelf;if(!coordinator)return;id<MediaPlaybackSettingsCoordinatorOwner> host=coordinator.owner;if(!host)return;if([coordinator menuSessionChangedSinceAdapter:builtAdapter item:nil episode:builtEpisode line:builtLine]){[coordinator refuseStaleMenuAction];return;}id<CCTVPlaybackEngine> current=(id<CCTVPlaybackEngine>)host.cicadaAdapter;BOOL ok=current&&[current respondsToSelector:@selector(selectTrackWithIndex:)]&&[current selectTrackWithIndex:index];BOOL verified=ok&&[coordinator verifyTrackSelectionForAdapter:current index:index kind:kind];[RuntimeDiagnostics.shared recordEvent:@"playback_track_selected" category:@"playback" fields:@{@"track_kind":kind,@"track_index":@(index),@"track_name":trackName?:@"",@"engine_selectable":@(canSelect),@"selection_succeeded":@(ok),@"selection_verified":@(verified),@"correlation_id":host.diagnosticTraceID?:@"",@"line_index":@(host.lineIndex),@"episode_index":@(host.episodeIndex)}];if(!ok)host.status.text=@"当前引擎未能切换轨道";else if(!verified)host.status.text=@"已发送切换请求，尚未确认是否切换";[coordinator refreshMenus];}];
            trackAct.state=isCurrent?UIMenuElementStateOn:UIMenuElementStateOff;
            [actions addObject:trackAct];
        }
        if(!actions.count)return nil;
        UIMenu *menu=[UIMenu menuWithTitle:title image:icon identifier:nil options:0 children:actions];
        menu.subtitle=selectionKnown?(currentName?:@"关闭"):[NSString stringWithFormat:@"%lu 个可选轨道 · 选中状态未确认",(unsigned long)kindTrackCount];
        return menu;
    }

    AVPlayerItem *item=owner.player.currentItem;BOOL ready=item&&item.status==AVPlayerItemStatusReadyToPlay&&[item.asset statusOfValueForKey:@"availableMediaCharacteristicsWithMediaSelectionOptions" error:NULL]==AVKeyValueStatusLoaded;AVMediaSelectionGroup *group=ready?[item.asset mediaSelectionGroupForMediaCharacteristic:characteristic]:nil;
    if(!group.options.count)return nil;
    NSMutableArray *actions=[NSMutableArray array];AVMediaSelection *selection=item.currentMediaSelection;AVMediaSelectionOption *selected=[selection selectedMediaOptionInMediaSelectionGroup:group];
    // T09：AV 分支同样抓取会话快照（item 对象 + 集/线路），点选时校验，
    // 换集后旧 option 不得作用于新 item 的 group。
    AVPlayerItem *builtItem=item;NSInteger builtEpisode=owner.episodeIndex;NSInteger builtLine=owner.lineIndex;
    if(group.allowsEmptySelection){UIAction *off=[UIAction actionWithTitle:@"关闭" image:nil identifier:nil handler:^(UIAction *action){MediaPlaybackSettingsCoordinator *coordinator=weakSelf;if(!coordinator)return;id<MediaPlaybackSettingsCoordinatorOwner> host=coordinator.owner;if(!host)return;if([coordinator menuSessionChangedSinceAdapter:nil item:builtItem episode:builtEpisode line:builtLine]){[coordinator refuseStaleMenuAction];return;}AVPlayerItem *current=host.player.currentItem;AVMediaSelectionGroup *currentGroup=current?[current.asset mediaSelectionGroupForMediaCharacteristic:characteristic]:nil;if(current&&currentGroup)[current selectMediaOption:nil inMediaSelectionGroup:currentGroup];[RuntimeDiagnostics.shared recordEvent:@"playback_track_selected" category:@"playback" fields:@{@"track_kind":kind,@"track_index":@(-1),@"track_name":@"off",@"engine_selectable":@(YES),@"selection_succeeded":@(YES),@"correlation_id":host.diagnosticTraceID?:@"",@"line_index":@(host.lineIndex),@"episode_index":@(host.episodeIndex)}];[coordinator refreshMenus];}];off.state=selected?UIMenuElementStateOff:UIMenuElementStateOn;[actions addObject:off];}
    for(AVMediaSelectionOption *option in group.options){NSString *name=option.displayName.length?option.displayName:@"默认";UIAction *optAct=[UIAction actionWithTitle:name image:nil identifier:nil handler:^(UIAction *action){MediaPlaybackSettingsCoordinator *coordinator=weakSelf;if(!coordinator)return;id<MediaPlaybackSettingsCoordinatorOwner> host=coordinator.owner;if(!host)return;if([coordinator menuSessionChangedSinceAdapter:nil item:builtItem episode:builtEpisode line:builtLine]){[coordinator refuseStaleMenuAction];return;}AVPlayerItem *current=host.player.currentItem;AVMediaSelectionGroup *currentGroup=current?[current.asset mediaSelectionGroupForMediaCharacteristic:characteristic]:nil;BOOL ok=NO;if(current&&currentGroup){[current selectMediaOption:option inMediaSelectionGroup:currentGroup];ok=YES;}[RuntimeDiagnostics.shared recordEvent:@"playback_track_selected" category:@"playback" fields:@{@"track_kind":kind,@"track_name":name,@"engine_selectable":@(YES),@"selection_succeeded":@(ok),@"correlation_id":host.diagnosticTraceID?:@"",@"line_index":@(host.lineIndex),@"episode_index":@(host.episodeIndex)}];[coordinator refreshMenus];}];optAct.state=[selected isEqual:option]?UIMenuElementStateOn:UIMenuElementStateOff;[actions addObject:optAct];}
    UIMenu *menu=[UIMenu menuWithTitle:title image:icon identifier:nil options:0 children:actions];
    menu.subtitle=selected?(selected.displayName.length?selected.displayName:@"默认"):(group.allowsEmptySelection?@"关闭":@"默认");
    return menu;
}

#pragma mark - 倍速

- (nullable UIMenu *)playbackRateMenu {
    id<MediaPlaybackSettingsCoordinatorOwner> owner=self.owner;
    BOOL supportsRate=[owner activeEngineSupportsRateWriting];
    owner.playbackSpeedButton.hidden=!supportsRate;
    if(!supportsRate){owner.playbackSpeedButton.menu=nil;return nil;}
    __weak typeof(self) weakSelf=self;NSMutableArray *rateActions=[NSMutableArray array];
    NSArray<NSNumber *> *rates=@[@0.5,@0.75,@1.0,@1.25,@1.5,@2.0,@3.0];double currentRate=[NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaPlaybackRate"]?[[NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaPlaybackRate"] doubleValue]:1.0;
    for(NSNumber *candidate in rates){double rate=candidate.doubleValue;NSString *title=rate==1.0?@"正常速度 (1.0×)":[NSString stringWithFormat:@"%.2g×",rate];UIAction *rateAct=[UIAction actionWithTitle:title image:nil identifier:nil handler:^(UIAction *action){[weakSelf.owner setPlaybackRate:rate];}];rateAct.state=fabs(currentRate-rate)<0.01?UIMenuElementStateOn:UIMenuElementStateOff;[rateActions addObject:rateAct];}
    UIMenu *menu=[UIMenu menuWithTitle:@"播放速度" image:[UIImage systemImageNamed:@"gauge.with.needle"] identifier:nil options:0 children:rateActions];
    menu.subtitle=fabs(currentRate-1.0)<0.01?@"正常 1.0×":[NSString stringWithFormat:@"%.2g×",currentRate];
    return menu;
}

#pragma mark - 外挂字幕

- (UIMenu *)externalSubtitleMenu {
    __weak typeof(self) weakSelf=self;
    id<MediaPlaybackSettingsCoordinatorOwner> owner=self.owner;
    // T09：外挂字幕 overlay 只在 AV 路径被喂数据与驱动（VC 只在 AV setup
    // 里调 loadExternalSubtitlesForResult、只在 AV 进度回调里调
    // updateForPlaybackTime）；adapter 路径下 overlay 无数据，字号/偏移/
    // 隐藏控件是无效控件，不提供，改给一句说明（标识符保持不变）。
    id<CCTVPlaybackEngine> adapter=(id<CCTVPlaybackEngine>)owner.cicadaAdapter;
    BOOL isMPV=adapter&&[adapter isKindOfClass:[MediaPlaybackMPVAdapter class]];
    if(isMPV){
        MediaPlaybackMPVAdapter *mpv=(MediaPlaybackMPVAdapter *)adapter;
        double curScale=mpv.subtitleScale>0?mpv.subtitleScale:1.0;
        double curDelay=mpv.subtitleDelay;
        UIAction *addFile=[UIAction actionWithTitle:@"添加外挂字幕…" image:[UIImage systemImageNamed:@"doc.badge.plus"] identifier:@"media.playback.mpv.extsub.add" handler:^(__unused UIAction *a){
            [weakSelf presentMPVSubtitlePickerForAdapter:mpv];
        }];
        UIAction *s1=[UIAction actionWithTitle:@"字号 · 标准 (1.0×)" image:nil identifier:nil handler:^(__unused UIAction *a){[mpv setSubtitleScale:1.0];[weakSelf refreshMenus];}];s1.state=fabs(curScale-1.0)<0.05?UIMenuElementStateOn:UIMenuElementStateOff;
        UIAction *s2=[UIAction actionWithTitle:@"字号 · 大号 (1.25×)" image:nil identifier:nil handler:^(__unused UIAction *a){[mpv setSubtitleScale:1.25];[weakSelf refreshMenus];}];s2.state=fabs(curScale-1.25)<0.05?UIMenuElementStateOn:UIMenuElementStateOff;
        UIAction *s3=[UIAction actionWithTitle:@"字号 · 超大 (1.5×)" image:nil identifier:nil handler:^(__unused UIAction *a){[mpv setSubtitleScale:1.5];[weakSelf refreshMenus];}];s3.state=fabs(curScale-1.5)<0.05?UIMenuElementStateOn:UIMenuElementStateOff;
        UIAction *dMinus=[UIAction actionWithTitle:@"时间轴 · 提前 0.5 秒" image:nil identifier:nil handler:^(__unused UIAction *a){[mpv setSubtitleDelay:mpv.subtitleDelay-0.5];[weakSelf refreshMenus];}];
        UIAction *dZero=[UIAction actionWithTitle:@"时间轴 · 重置 0 秒" image:nil identifier:nil handler:^(__unused UIAction *a){[mpv setSubtitleDelay:0.0];[weakSelf refreshMenus];}];
        UIAction *dPlus=[UIAction actionWithTitle:@"时间轴 · 延后 0.5 秒" image:nil identifier:nil handler:^(__unused UIAction *a){[mpv setSubtitleDelay:mpv.subtitleDelay+0.5];[weakSelf refreshMenus];}];
        NSMutableArray<UIMenuElement *> *children=[NSMutableArray arrayWithObjects:addFile,s1,s2,s3,dMinus,dZero,dPlus,nil];
        NSMutableArray<UIAction *> *secActs=[NSMutableArray array];
        [secActs addObject:[UIAction actionWithTitle:@"关闭副字幕" image:nil identifier:nil handler:^(__unused UIAction *a){[mpv selectSecondarySubtitleTrackWithIndex:-1];[weakSelf refreshMenus];}]];
        for(NSDictionary *t in [mpv availableTracks]){
            if(![t[@"type"] isEqual:@"subtitle"])continue;
            NSInteger idx=[t[@"index"] integerValue];
            NSString *nm=[t[@"name"] isKindOfClass:NSString.class]?t[@"name"]:@"字幕";
            [secActs addObject:[UIAction actionWithTitle:nm image:nil identifier:nil handler:^(__unused UIAction *a){[mpv selectSecondarySubtitleTrackWithIndex:idx];[weakSelf.owner showGestureFeedback:@"已切换副字幕"];[weakSelf refreshMenus];}]];
        }
        if(secActs.count>1)[children addObject:[UIMenu menuWithTitle:@"双字幕（副字幕）" image:[UIImage systemImageNamed:@"captions.bubble.fill"] identifier:@"media.playback.mpv.extsub.secondary" options:0 children:secActs]];
        UIMenu *mpvSub=[UIMenu menuWithTitle:@"外挂字幕调节" image:[UIImage systemImageNamed:@"captions.bubble"] identifier:@"media.playback.menu.extsub" options:0 children:children];
        mpvSub.subtitle=[NSString stringWithFormat:@"%.2g× · %+.1fs",curScale,curDelay];
        return mpvSub;
    }
    BOOL enabled=owner.subtitleOverlay?owner.subtitleOverlay.subtitlesEnabled:YES;
    UIAction *addFile=[UIAction actionWithTitle:@"添加外挂字幕…" image:[UIImage systemImageNamed:@"doc.badge.plus"] identifier:@"media.playback.extsub.add" handler:^(__unused UIAction *a){
        [weakSelf presentMPVSubtitlePickerForAdapter:nil];
    }];
    UIAction *toggle=[UIAction actionWithTitle:(enabled?@"隐藏外挂字幕":@"显示外挂字幕") image:[UIImage systemImageNamed:@"captions.bubble"] identifier:nil handler:^(__unused UIAction *a){
        [weakSelf.owner ensureSubtitleOverlayInstalled];
        weakSelf.owner.subtitleOverlay.subtitlesEnabled=!enabled;
        [weakSelf refreshMenus];
    }];
    UIAction *scaleStd=[UIAction actionWithTitle:@"字号 · 标准 (1.0×)" image:nil identifier:nil handler:^(__unused UIAction *a){[weakSelf.owner ensureSubtitleOverlayInstalled];weakSelf.owner.subtitleOverlay.fontScale=1.0;[weakSelf refreshMenus];}];
    UIAction *scaleLg=[UIAction actionWithTitle:@"字号 · 大号 (1.25×)" image:nil identifier:nil handler:^(__unused UIAction *a){[weakSelf.owner ensureSubtitleOverlayInstalled];weakSelf.owner.subtitleOverlay.fontScale=1.25;[weakSelf refreshMenus];}];
    UIAction *scaleXl=[UIAction actionWithTitle:@"字号 · 超大 (1.5×)" image:nil identifier:nil handler:^(__unused UIAction *a){[weakSelf.owner ensureSubtitleOverlayInstalled];weakSelf.owner.subtitleOverlay.fontScale=1.5;[weakSelf refreshMenus];}];
    UIAction *offMinus=[UIAction actionWithTitle:@"时间轴 · 提前 0.5 秒" image:nil identifier:nil handler:^(__unused UIAction *a){[weakSelf.owner ensureSubtitleOverlayInstalled];weakSelf.owner.subtitleOverlay.timeOffset-=0.5;[weakSelf refreshMenus];}];
    UIAction *offZero=[UIAction actionWithTitle:@"时间轴 · 重置 0 秒" image:nil identifier:nil handler:^(__unused UIAction *a){[weakSelf.owner ensureSubtitleOverlayInstalled];weakSelf.owner.subtitleOverlay.timeOffset=0.0;[weakSelf refreshMenus];}];
    UIAction *offPlus=[UIAction actionWithTitle:@"时间轴 · 延后 0.5 秒" image:nil identifier:nil handler:^(__unused UIAction *a){[weakSelf.owner ensureSubtitleOverlayInstalled];weakSelf.owner.subtitleOverlay.timeOffset+=0.5;[weakSelf refreshMenus];}];
    UIMenu *menu=[UIMenu menuWithTitle:@"外挂字幕调节" image:[UIImage systemImageNamed:@"captions.bubble"] identifier:@"media.playback.menu.extsub" options:0 children:@[addFile,toggle,scaleStd,scaleLg,scaleXl,offMinus,offZero,offPlus]];
    menu.subtitle=owner.subtitleOverlay.cueCount?[NSString stringWithFormat:@"%lu 条 · %.2g× · %+.1fs",(unsigned long)owner.subtitleOverlay.cueCount,owner.subtitleOverlay.fontScale,owner.subtitleOverlay.timeOffset]:@"支持 SRT / ASS / VTT";
    return menu;
}

- (nullable UIMenu *)hdrAndVideoEnhancementMenu {
    __weak typeof(self) weakSelf=self;
    id<MediaPlaybackSettingsCoordinatorOwner> owner=self.owner;
    MediaPlaybackMPVAdapter *mpv=[owner.cicadaAdapter isKindOfClass:MediaPlaybackMPVAdapter.class]?(MediaPlaybackMPVAdapter *)owner.cicadaAdapter:nil;
    NSString *curHDR=[NSUserDefaults.standardUserDefaults stringForKey:@"cctv.mpvHDRMode.v1"]?:@"auto";
    NSMutableArray<UIMenuElement *> *items=[NSMutableArray array];
    for(NSDictionary *opt in @[@{@"t":@"HDR · 自动 (EDR)",@"v":@"auto"},@{@"t":@"HDR · 强制 EDR",@"v":@"edr"},@{@"t":@"HDR · SDR 色调映射",@"v":@"sdr"}]){
        NSString *v=opt[@"v"];
        UIAction *a=[UIAction actionWithTitle:opt[@"t"] image:nil identifier:nil handler:^(__unused UIAction *act){
            [NSUserDefaults.standardUserDefaults setObject:v forKey:@"cctv.mpvHDRMode.v1"];
            [weakSelf.owner showGestureFeedback:@"HDR 模式已保存（重播或切集生效）"];
            [weakSelf refreshMenus];
        }];
        a.state=[curHDR isEqualToString:v]?UIMenuElementStateOn:UIMenuElementStateOff;
        [items addObject:a];
    }
    if(mpv){
        [items addObject:[UIAction actionWithTitle:@"旋转画面 +90°" image:[UIImage systemImageNamed:@"rotate.right"] identifier:nil handler:^(__unused UIAction *a){[mpv setVideoRotate:mpv.videoRotate+90];[weakSelf.owner showGestureFeedback:[NSString stringWithFormat:@"旋转 %ld°",(long)mpv.videoRotate]];}]];
        UIAction *mirror=[UIAction actionWithTitle:@"水平镜像" image:[UIImage systemImageNamed:@"arrow.left.and.right.righttriangle.left.righttriangle.right"] identifier:nil handler:^(__unused UIAction *a){[mpv setMirrorHorizontal:!mpv.mirrorHorizontal vertical:mpv.mirrorVertical];[weakSelf refreshMenus];}];
        mirror.state=mpv.mirrorHorizontal?UIMenuElementStateOn:UIMenuElementStateOff;
        [items addObject:mirror];
        UIAction *deband=[UIAction actionWithTitle:@"去色带 (Deband)" image:nil identifier:nil handler:^(__unused UIAction *a){[mpv setDebandEnabled:!mpv.debandEnabled];[weakSelf refreshMenus];}];
        deband.state=mpv.debandEnabled?UIMenuElementStateOn:UIMenuElementStateOff;
        [items addObject:deband];
        NSString *nextDeint=[mpv.deinterlaceMode isEqualToString:@"yes"]?@"no":([mpv.deinterlaceMode isEqualToString:@"no"]?@"auto":@"yes");
        [items addObject:[UIAction actionWithTitle:[NSString stringWithFormat:@"去隔行：%@",mpv.deinterlaceMode?:@"auto"] image:nil identifier:nil handler:^(__unused UIAction *a){[mpv setDeinterlaceMode:nextDeint];[weakSelf refreshMenus];}]];
        [items addObject:[UIAction actionWithTitle:@"画面增强 · 鲜艳" image:nil identifier:nil handler:^(__unused UIAction *a){[mpv setVideoEqualizerBrightness:0 contrast:8 saturation:15 gamma:0];[weakSelf.owner showGestureFeedback:@"已应用鲜艳预设"];}]];
        [items addObject:[UIAction actionWithTitle:@"画面增强 · 重置" image:nil identifier:nil handler:^(__unused UIAction *a){[mpv setVideoEqualizerBrightness:0 contrast:0 saturation:0 gamma:0];[mpv setVideoZoom:0];[mpv setVideoAspectOverride:@"auto"];[weakSelf.owner showGestureFeedback:@"已重置画面参数"];}]];
    }
    return [UIMenu menuWithTitle:@"HDR 与画质" image:[UIImage systemImageNamed:@"sparkles.tv"] identifier:@"media.playback.menu.hdr" options:0 children:items];
}

- (nullable UIMenu *)audioEnhancementMenu {
    id<MediaPlaybackSettingsCoordinatorOwner> owner=self.owner;
    MediaPlaybackMPVAdapter *mpv=[owner.cicadaAdapter isKindOfClass:MediaPlaybackMPVAdapter.class]?(MediaPlaybackMPVAdapter *)owner.cicadaAdapter:nil;
    if(!mpv)return nil;
    __weak typeof(self) weakSelf=self;
    NSMutableArray<UIMenuElement *> *items=[NSMutableArray array];
    UIAction *norm=[UIAction actionWithTitle:@"人声增强 / 响度均衡" image:[UIImage systemImageNamed:@"waveform.circle"] identifier:nil handler:^(__unused UIAction *a){[mpv setAudioNormalizeEnabled:!mpv.audioNormalizeEnabled];[weakSelf refreshMenus];}];
    norm.state=mpv.audioNormalizeEnabled?UIMenuElementStateOn:UIMenuElementStateOff;
    [items addObject:norm];
    UIAction *pitch=[UIAction actionWithTitle:@"变速音调校正" image:nil identifier:nil handler:^(__unused UIAction *a){[mpv setPitchCorrectionEnabled:!mpv.pitchCorrectionEnabled];[weakSelf refreshMenus];}];
    pitch.state=mpv.pitchCorrectionEnabled?UIMenuElementStateOn:UIMenuElementStateOff;
    [items addObject:pitch];
    [items addObject:[UIAction actionWithTitle:[NSString stringWithFormat:@"音量增益：%ld%% → +25%%",(long)llround(mpv.volumeGain)] image:[UIImage systemImageNamed:@"speaker.wave.3"] identifier:nil handler:^(__unused UIAction *a){double next=mpv.volumeGain>=200?100:MIN(250,mpv.volumeGain+25);[mpv setVolumeGain:next];[weakSelf.owner showGestureFeedback:[NSString stringWithFormat:@"音量增益 %.0f%%",next]];[weakSelf refreshMenus];}]];
    [items addObject:[UIAction actionWithTitle:@"音频延迟 -0.1s" image:nil identifier:nil handler:^(__unused UIAction *a){[mpv setAudioDelay:mpv.audioDelay-0.1];[weakSelf.owner showGestureFeedback:[NSString stringWithFormat:@"音频偏移 %+.1fs",mpv.audioDelay]];}]];
    [items addObject:[UIAction actionWithTitle:@"音频延迟 +0.1s" image:nil identifier:nil handler:^(__unused UIAction *a){[mpv setAudioDelay:mpv.audioDelay+0.1];[weakSelf.owner showGestureFeedback:[NSString stringWithFormat:@"音频偏移 %+.1fs",mpv.audioDelay]];}]];
    for(NSString *m in @[@"auto",@"stereo",@"mono"]){
        NSString *label=[m isEqualToString:@"auto"]?@"声道 · 自动":([m isEqualToString:@"stereo"]?@"声道 · 立体声":@"声道 · 单声道");
        UIAction *c=[UIAction actionWithTitle:label image:nil identifier:nil handler:^(__unused UIAction *a){[mpv setAudioChannelsMode:m];[weakSelf refreshMenus];}];
        c.state=[mpv.audioChannelsMode isEqualToString:m]?UIMenuElementStateOn:UIMenuElementStateOff;
        [items addObject:c];
    }
    return [UIMenu menuWithTitle:@"音频增强" image:[UIImage systemImageNamed:@"slider.horizontal.3"] identifier:@"media.playback.menu.audiofx" options:0 children:items];
}

- (nullable UIMenu *)chaptersMenu {
    id<MediaPlaybackSettingsCoordinatorOwner> owner=self.owner;
    MediaPlaybackMPVAdapter *mpv=[owner.cicadaAdapter isKindOfClass:MediaPlaybackMPVAdapter.class]?(MediaPlaybackMPVAdapter *)owner.cicadaAdapter:nil;
    if(!mpv)return nil;
    NSArray<NSDictionary *> *chapters=[mpv availableChapters];
    if(!chapters.count)return nil;
    __weak typeof(self) weakSelf=self;
    NSMutableArray<UIAction *> *acts=[NSMutableArray array];
    for(NSDictionary *ch in chapters){
        NSInteger idx=[ch[@"index"] integerValue];
        NSString *t=[ch[@"title"] isKindOfClass:NSString.class]?ch[@"title"]:@"章节";
        double sec=[ch[@"time"] doubleValue];
        NSString *label=[NSString stringWithFormat:@"%02ld:%02ld · %@",(long)(sec/60),(long)((NSInteger)sec%60),t];
        [acts addObject:[UIAction actionWithTitle:label image:nil identifier:nil handler:^(__unused UIAction *a){[mpv selectChapterAtIndex:idx];[weakSelf.owner showGestureFeedback:t];}]];
    }
    return [UIMenu menuWithTitle:@"章节跳转" image:[UIImage systemImageNamed:@"list.bullet.indent"] identifier:@"media.playback.menu.chapters" options:0 children:acts];
}

#pragma mark - 顶层菜单

// 解码模式切换经宿主回调（B-P1 契约）：解码菜单动作先到协调器，再转给宿主执行切换。
- (void)applyDecodeModeChange:(NSString *)val {id<MediaPlaybackSettingsCoordinatorOwner> host=self.owner;if(!host)return;[host applyDecodeModeChange:val];}

- (UIMenu *)playbackOptionsMenu {
    __weak typeof(self) weakSelf=self;
    id<MediaPlaybackSettingsCoordinatorOwner> owner=self.owner;
    if(owner.playbackSpeedButton)owner.playbackSpeedButton.menu=[self playbackRateMenu];
    NSArray *gravityValues=@[@{@"title":@"画面适应",@"value":AVLayerVideoGravityResizeAspect},@{@"title":@"铺满裁切",@"value":AVLayerVideoGravityResizeAspectFill},@{@"title":@"拉伸填满",@"value":AVLayerVideoGravityResize}];
    NSMutableArray *gravityActions=[NSMutableArray array];NSString *currentGravity=[NSUserDefaults.standardUserDefaults stringForKey:@"cctv.mediaVideoGravity"]?:AVLayerVideoGravityResizeAspect;
    NSString *currentGravityTitle=@"画面适应";
    for(NSDictionary *option in gravityValues){NSString *value=option[@"value"];BOOL active=[currentGravity isEqual:value];if(active)currentGravityTitle=option[@"title"];UIAction *gravAct=[UIAction actionWithTitle:option[@"title"] image:nil identifier:nil handler:^(UIAction *action){[weakSelf.owner setVideoGravity:value];}];gravAct.state=active?UIMenuElementStateOn:UIMenuElementStateOff;[gravityActions addObject:gravAct];}
    UIMenu *gravityMenu=[UIMenu menuWithTitle:@"画面比例" image:[UIImage systemImageNamed:@"aspectratio"] identifier:nil options:0 children:gravityActions];
    gravityMenu.subtitle=currentGravityTitle;

    UIAction *intro=[UIAction actionWithTitle:@"将当前时间记为片头结束" image:[UIImage systemImageNamed:@"forward.end"] identifier:nil handler:^(UIAction *action){[weakSelf.owner rememberIntroEnd];}];
    UIAction *outro=[UIAction actionWithTitle:@"将剩余时间记为片尾" image:[UIImage systemImageNamed:@"forward.end.fill"] identifier:nil handler:^(UIAction *action){[weakSelf.owner rememberOutroSkip];}];
    UIAction *clear=[UIAction actionWithTitle:@"清除本片跳过位置" image:[UIImage systemImageNamed:@"eraser"] identifier:nil handler:^(UIAction *action){id<MediaPlaybackSettingsCoordinatorOwner> host=weakSelf.owner;[MediaPlaybackStateStore clearSkipPointsForContext:host.context?:@{}];[host updateSkipButtonForCurrentPosition];host.status.text=@"已清除本片的片头片尾位置";}];
    clear.attributes=UIMenuElementAttributesDestructive;
    UIMenu *skipMenu=[UIMenu menuWithTitle:@"片头片尾跳过" image:[UIImage systemImageNamed:@"forward.end.alt"] identifier:@"media.playback.menu.skip" options:0 children:@[intro,outro,clear]];
    skipMenu.subtitle=@"设置片头 / 片尾 / 清除";

    BOOL keepAwake=[NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaKeepScreenAwake"]?[NSUserDefaults.standardUserDefaults boolForKey:@"cctv.mediaKeepScreenAwake"]:YES;
    UIAction *awake=[UIAction actionWithTitle:@"保持屏幕常亮" image:[UIImage systemImageNamed:@"sun.max"] identifier:nil handler:^(UIAction *action){[weakSelf.owner setKeepScreenAwake:!keepAwake];}];
    awake.state=keepAwake?UIMenuElementStateOn:UIMenuElementStateOff;

    UIAction *autoNextAction=[owner autoPlayNextAction];
    UIAction *danmaku=[owner danmakuDisabledAction];
    UIMenu *decodeMenu=[owner decodeModeMenu];

    UIAction *copyDiag=[UIAction actionWithTitle:@"复制流媒体诊断信息" image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil handler:^(__unused UIAction *a){[weakSelf.owner copyCurrentStreamDiagnostics];}];
    UIAction *openMonitor=[UIAction actionWithTitle:@"站点与播放适配监测" image:[UIImage systemImageNamed:@"waveform.path.ecg"] identifier:nil handler:^(__unused UIAction *a){[weakSelf.owner openAdaptationMonitor];}];
    NSMutableArray<UIMenuElement *> *episodeNav=[NSMutableArray array];
    if(owner.episodeIndex>0&&owner.episodes.count>1){
        [episodeNav addObject:[UIAction actionWithTitle:@"播放上一集" image:[UIImage systemImageNamed:@"backward.end.fill"] identifier:nil handler:^(__unused UIAction *a){[weakSelf.owner playPreviousEpisodeManually];}]];
    }
    if(owner.episodeIndex+1<owner.episodes.count){
        [episodeNav addObject:[UIAction actionWithTitle:@"播放下一集" image:[UIImage systemImageNamed:@"forward.end.fill"] identifier:nil handler:^(__unused UIAction *a){[weakSelf.owner playNextEpisodeManually];}]];
    }
    UIMenu *subtitleMenu=[self subtitleSelectionMenu];
    UIMenu *audioMenu=[self audioSelectionMenu];
    NSMutableArray<UIMenuElement *> *avChildren=[NSMutableArray arrayWithObjects:decodeMenu,[owner externalSubtitleMenu],danmaku,nil];
    if(subtitleMenu)[avChildren insertObject:subtitleMenu atIndex:1];
    if(audioMenu)[avChildren insertObject:audioMenu atIndex:avChildren.count-1];
    UIMenu *hdrMenu=[self hdrAndVideoEnhancementMenu];
    if(hdrMenu)[avChildren addObject:hdrMenu];
    UIMenu *audioFx=[self audioEnhancementMenu];
    if(audioFx)[avChildren addObject:audioFx];
    UIMenu *playbackGroup=[UIMenu menuWithTitle:@"音画与解码" image:nil identifier:@"media.playback.menu.av" options:0 children:avChildren];

    NSMutableArray<UIMenuElement *> *controlsChildren=[NSMutableArray arrayWithObjects:gravityMenu,[owner playbackSleepTimerMenu],nil];
    UIMenu *chapters=[self chaptersMenu];
    if(chapters)[controlsChildren addObject:chapters];
    MediaPlaybackMPVAdapter *mpv=[owner.cicadaAdapter isKindOfClass:MediaPlaybackMPVAdapter.class]?(MediaPlaybackMPVAdapter *)owner.cicadaAdapter:nil;
    if(mpv){
        UIAction *abSet=[UIAction actionWithTitle:(mpv.abLoopA<0?@"A-B 复读：设起点 A":(mpv.abLoopB<0?@"A-B 复读：设终点 B":@"A-B 复读：清除")) image:[UIImage systemImageNamed:@"repeat"] identifier:@"media.playback.menu.abloop" handler:^(__unused UIAction *a){
            if(mpv.abLoopA<0){[mpv setABLoopA:mpv.currentPosition];[weakSelf.owner showGestureFeedback:@"已设复读起点 A"];}
            else if(mpv.abLoopB<0){
                if(mpv.currentPosition<=mpv.abLoopA){[weakSelf.owner showGestureFeedback:@"终点 B 需大于起点 A"];return;}
                [mpv setABLoopB:mpv.currentPosition];[weakSelf.owner showGestureFeedback:@"已开启 A-B 复读"];
            }
            else{[mpv clearABLoop];[weakSelf.owner showGestureFeedback:@"已清除 A-B 复读"];}
            [weakSelf refreshMenus];
        }];
        [controlsChildren addObject:abSet];
    }
    if(mpv||owner.player.currentItem){
        UIAction *shot=[UIAction actionWithTitle:@"截图" image:[UIImage systemImageNamed:@"camera"] identifier:@"media.playback.menu.screenshot" handler:^(__unused UIAction *a){
            UIViewController *vc=[weakSelf.owner isKindOfClass:UIViewController.class]?(UIViewController *)weakSelf.owner:nil;
            if(vc&&[weakSelf.owner respondsToSelector:@selector(captureAndPresentScreenshotFromViewController:)]){
                [weakSelf.owner captureAndPresentScreenshotFromViewController:vc];
            }else if(mpv&&vc){
                [mpv captureScreenshotWithCompletion:^(UIImage *img, NSError *err){
                    if(!img){[weakSelf.owner showGestureFeedback:err.localizedDescription?:@"截图失败"];return;}
                    UIActivityViewController *av=[[UIActivityViewController alloc] initWithActivityItems:@[img] applicationActivities:nil];
                    av.popoverPresentationController.sourceView=vc.view;
                    av.popoverPresentationController.sourceRect=CGRectMake(CGRectGetMidX(vc.view.bounds),CGRectGetMidY(vc.view.bounds),1,1);
                    [vc presentViewController:av animated:YES completion:nil];
                }];
            }
        }];
        [controlsChildren addObject:shot];
    }
    if(AVPictureInPictureController.isPictureInPictureSupported&&[owner respondsToSelector:@selector(togglePictureInPicture)]){
        BOOL pipActive=([owner respondsToSelector:@selector(isPictureInPictureActive)]&&[owner isPictureInPictureActive])||([owner respondsToSelector:@selector(pictureInPictureActive)]&&[[(NSObject *)owner valueForKey:@"pictureInPictureActive"] boolValue]);
        UIAction *pipAction=[UIAction actionWithTitle:(pipActive?@"退出画中画":@"画中画") image:[UIImage systemImageNamed:(pipActive?@"pip.exit":@"pip.enter")] identifier:@"media.playback.menu.pip" handler:^(__unused UIAction *a){[weakSelf.owner togglePictureInPicture];}];
        [controlsChildren insertObject:pipAction atIndex:0];
    }
    if([owner activeEngineSupportsRateWriting])[controlsChildren insertObject:[self playbackRateMenu] atIndex:0];
    UIAction *dlnaCast=[UIAction actionWithTitle:@"DLNA 投屏" image:[UIImage systemImageNamed:@"tv.badge.wifi"] identifier:@"media.playback.menu.dlna" handler:^(__unused UIAction *a){
        UIViewController *vc=[weakSelf.owner isKindOfClass:UIViewController.class]?(UIViewController *)weakSelf.owner:nil;
        NSDictionary *res=[weakSelf.owner respondsToSelector:@selector(result)]?[(NSObject *)weakSelf.owner valueForKey:@"result"]:nil;
        NSString *urlStr=[res[@"url"] isKindOfClass:NSString.class]?res[@"url"]:nil;
        NSURL *url=urlStr.length?[NSURL URLWithString:urlStr]:nil;
        NSString *title=[res[@"title"] isKindOfClass:NSString.class]?res[@"title"]:(vc.title?:@"当前视频");
        if(vc)[HostDLNACastManager presentPickerFrom:vc mediaURL:url title:title];
    }];
    [controlsChildren addObject:dlnaCast];
    UIMenu *controlsGroup=[UIMenu menuWithTitle:@"播放控制" image:nil identifier:@"media.playback.menu.controls" options:0 children:controlsChildren];
    UIMenu *prefsGroup=[UIMenu menuWithTitle:@"观看偏好" image:nil identifier:@"media.playback.menu.prefs" options:0 children:@[autoNextAction,awake,skipMenu]];
    BOOL statsOn=[NSUserDefaults.standardUserDefaults boolForKey:MediaPlaybackStatsHUDPreferenceKey];
    UIAction *statsToggle=[UIAction actionWithTitle:@"播放统计 HUD" image:[UIImage systemImageNamed:@"chart.bar.xaxis"] identifier:@"media.playback.menu.stats" handler:^(__unused UIAction *a){
        BOOL next=![NSUserDefaults.standardUserDefaults boolForKey:MediaPlaybackStatsHUDPreferenceKey];
        [NSUserDefaults.standardUserDefaults setBool:next forKey:MediaPlaybackStatsHUDPreferenceKey];
        [NSNotificationCenter.defaultCenter postNotificationName:MediaPlaybackStatsHUDPreferenceDidChangeNotification object:nil];
        [weakSelf refreshMenus];
    }];
    statsToggle.state=statsOn?UIMenuElementStateOn:UIMenuElementStateOff;
    UIMenu *diagGroup=[UIMenu menuWithTitle:@"诊断与监测" image:nil identifier:@"media.playback.menu.diag" options:0 children:@[statsToggle,openMonitor,copyDiag]];
    NSMutableArray<UIMenuElement *> *topChildren=[NSMutableArray array];
    if(episodeNav.count)[topChildren addObject:[UIMenu menuWithTitle:@"" image:nil identifier:@"media.playback.menu.episodes" options:UIMenuOptionsDisplayInline children:episodeNav]];
    [topChildren addObjectsFromArray:@[playbackGroup,controlsGroup,prefsGroup,diagGroup]];
    UIMenu *menu=[UIMenu menuWithChildren:topChildren];if(owner.inlineOptionsButton)owner.inlineOptionsButton.menu=menu;return menu;
}

@end
