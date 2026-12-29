#import "RootViewController_Internal.h"
#import "RootViewController+CatalogModernUI.h"
#import "HostPerfMetrics.h"
#import "HostGlassActionSheetViewController.h"
#import "ChannelSQLiteIndex.h"
#import "HostLibraryStore.h"
#import "HostListDiffHelper.h"
#import <objc/runtime.h>

static char CCTVCatalogIncrementalRefreshKey;
static char CCTVCatalogFilterQueueKey;
static char CCTVCatalogFilterGenerationKey;
static char CCTVCatalogVersionKey;
static char CCTVCatalogLastIndexedVersionKey;

static NSUInteger CCTVBumpCatalogVersion(id owner) {
    NSUInteger next = [objc_getAssociatedObject(owner, &CCTVCatalogVersionKey) unsignedIntegerValue] + 1;
    objc_setAssociatedObject(owner, &CCTVCatalogVersionKey, @(next), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return next;
}
static NSUInteger CCTVCurrentCatalogVersion(id owner) {
    return [objc_getAssociatedObject(owner, &CCTVCatalogVersionKey) unsignedIntegerValue];
}

static NSString *CCTVCatchupExplicitEPGID(NSDictionary *channel) {
    NSString *value=[channel[@"epgID"] isKindOfClass:NSString.class]?channel[@"epgID"]:@"";
    return [[value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
}

static BOOL CCTVCatchupSourceEnabled(NSDictionary *channel, NSSet<NSString *> *disabled) {
    NSArray *owners=CCTVStringArrayValue(channel[@"subscriptionSources"]);
    if(!owners.count)return YES; // Legacy or synthetic channels may not have subscription metadata.
    for(id owner in owners)if([owner isKindOfClass:NSString.class] && ![disabled containsObject:owner])return YES;
    return NO;
}

static BOOL CCTVCatchupIdentityCompatible(NSDictionary *channel, NSDictionary *candidate) {
    NSString *left=CCTVCatchupExplicitEPGID(channel),*right=CCTVCatchupExplicitEPGID(candidate);
    return !left.length || !right.length || [left isEqualToString:right];
}

@implementation RootViewController (Catalog)

- (void)loadChannels {
    NSString *path = [[NSBundle mainBundle] pathForResource:@"channels" ofType:@"json"];
    NSArray *arr = nil;
    if (path) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (data) arr = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    }
    self.allChannels = [arr isKindOfClass:NSArray.class] ? arr : @[]; CCTVBumpCatalogVersion(self);
    self.shownChannels = self.allChannels;
    self.favorites = [NSMutableArray arrayWithArray:[HostLibraryStore.shared allFavorites] ?: @[]];
    self.altSources = [NSMutableDictionary dictionary];
    self.epgCache = [NSMutableDictionary dictionary];
    // 冷启动时 EPG 磁盘缓存改为首屏后载入（RootViewController schedulePostFirstScreenStartupTasks）；
    // 首屏之后的重新载入（如配置恢复）仍同步读取，行为不变。
    if (HostPerfMetrics.shared.hasReachedFirstScreen) [self loadEPGCache];
    self.epgInflight = [NSMutableSet set];
    self.recents = [NSMutableArray arrayWithArray:[HostLibraryStore.shared recents] ?: @[]];
    self.subscriptions = [NSMutableArray array];
    self.subscriptionURLs = [NSMutableSet set];
    self.subscriptionRequestVersions = [NSMutableDictionary dictionary];
    NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:@"subscriptions"];
    NSMutableDictionary<NSString *,NSString *> *migratedIDs=[NSMutableDictionary dictionary];
    // Build one snapshot instead of copying every preceding subscription per append.
    NSMutableArray *channels = [self.allChannels mutableCopy];
    NSMutableSet *favoriteIDs = [NSMutableSet setWithArray:self.favorites];
    for (NSString *u in saved) {
        NSString *key=[ProfileStore isHTTP:u]?[self stableURLKey:u]:([ProfileStore isSource:u]?u:nil);
        if(!key.length)continue;[self.subscriptionURLs addObject:key];
        NSArray *cache=[ProfileStore metadata:key][@"cachedChannels"];
        if([cache isKindOfClass:NSArray.class]){
            for(id value in cache){
                if(![value isKindOfClass:NSDictionary.class])continue;
                NSString *url=[self stableURLKey:value[@"remoteURL"]];
                if(!url.length)continue;
                NSMutableDictionary *channel=[value mutableCopy];
                NSString *newID=CCTVSubscriptionChannelID(key,url);
                if([favoriteIDs containsObject:url] && ![favoriteIDs containsObject:newID]){
                    [favoriteIDs addObject:newID];
                    [self.favorites addObject:newID];
                }
                NSString *oldID=[value[@"id"] isKindOfClass:NSString.class]?value[@"id"]:url;
                if(![oldID isEqual:newID]&&!migratedIDs[oldID])migratedIDs[oldID]=newID;
                channel[@"id"]=newID;
                channel[@"subscriptionSources"]=@[key];
                [channels addObject:channel];
            }
        }
        [self.deferredLocalSubscriptions addObject:key];
    }
    for(NSUInteger i=0;i<self.recents.count;i++){
        NSDictionary *recent=self.recents[i];
        NSString *identifier=migratedIDs[recent[@"id"]?:@""];
        if(identifier){NSMutableDictionary *updated=[recent mutableCopy];updated[@"id"]=identifier;self.recents[i]=updated;}
    }
    if(migratedIDs.count){
        NSUserDefaults *defaults=NSUserDefaults.standardUserDefaults;
        [HostLibraryStore.shared replaceRecents:self.recents];
        [self.favorites removeObjectsInArray:migratedIDs.allKeys];
        [HostLibraryStore.shared replaceFavorites:self.favorites];
        NSDictionary *last=[defaults dictionaryForKey:@"lastChannel"];
        NSString *identifier=migratedIDs[last[@"id"]?:@""];
        if(identifier){NSMutableDictionary *updated=[last mutableCopy];updated[@"id"]=identifier;[defaults setObject:updated forKey:@"lastChannel"];}
    }
    NSMutableDictionary *unique=[NSMutableDictionary dictionary];NSMutableArray *dedup=[NSMutableArray array];for(id rawChannel in channels){if(![rawChannel isKindOfClass:NSDictionary.class])continue;NSDictionary *c=rawChannel;NSString *cid=[c[@"id"] isKindOfClass:NSString.class]?c[@"id"]:nil;if(!cid.length){[dedup addObject:c];continue;}NSNumber *index=unique[cid];if(index){NSMutableDictionary *existing=[dedup[index.unsignedIntegerValue] mutableCopy];NSMutableSet *owners=[NSMutableSet setWithArray:CCTVStringArrayValue(existing[@"subscriptionSources"])];[owners addObjectsFromArray:CCTVStringArrayValue(c[@"subscriptionSources"])];if(owners.count)existing[@"subscriptionSources"]=owners.allObjects;dedup[index.unsignedIntegerValue]=existing;}else{unique[cid]=@(dedup.count);[dedup addObject:c];}}self.allChannels=dedup; CCTVBumpCatalogVersion(self);
    [self.altSources removeAllObjects];
    for(NSDictionary *c in self.allChannels){
        NSString *url=[c[@"remoteURL"] isKindOfClass:NSString.class]?c[@"remoteURL"]:@"";
        NSString *groupKey=CCTVRouteGroupKey(c);
        if(!url.length||!groupKey.length)continue;
        if(!self.altSources[groupKey])self.altSources[groupKey]=[NSMutableArray array];
        if(![self.altSources[groupKey] containsObject:url])[self.altSources[groupKey] addObject:url];
    }
    self.shownChannels=self.allChannels;
    [self applyFilter];
    [self log:@"频道 %lu 个 / 线路 %lu 条",
         (unsigned long)self.allChannels.count,
         (unsigned long)[[self.allChannels valueForKeyPath:@"@sum.routes.@count"] integerValue]];
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)t contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)ip point:(CGPoint)point {
    NSArray *rows=[self channelsForSection:ip.section tableView:t];
    if(ip.row<0||ip.row>=(NSInteger)rows.count)return nil;
    NSDictionary *ch=rows[(NSUInteger)ip.row];__weak typeof(self) w=self;
    return [UIContextMenuConfiguration configurationWithIdentifier:ch[@"id"] previewProvider:nil actionProvider:^UIMenu *(NSArray *suggested){
        BOOL favorite=[w.favorites containsObject:ch[@"id"]];
        BOOL pinned=[HostLibraryStore.shared isPinned:ch[@"id"]?:@""];
        UIAction *play=[UIAction actionWithTitle:@"立即播放" image:[UIImage systemImageNamed:@"play.fill"] identifier:nil handler:^(UIAction *a){[w selectChannel:ch];}];
        UIAction *fav=[UIAction actionWithTitle:favorite?@"取消收藏":@"收藏频道" image:[UIImage systemImageNamed:favorite?@"heart.slash":@"heart"] identifier:nil handler:^(UIAction *a){if(favorite){[w.favorites removeObject:ch[@"id"]];[HostLibraryStore.shared removeFavorite:ch[@"id"]];}else{[w.favorites addObject:ch[@"id"]];[HostLibraryStore.shared addFavorite:ch[@"id"]];}[w configureCatalogNavigation];[w applyFilter];}];
        UIAction *pinAct=[UIAction actionWithTitle:pinned?@"取消置顶":@"置顶频道" image:[UIImage systemImageNamed:pinned?@"pin.slash":@"pin"] identifier:nil handler:^(UIAction *a){[w togglePinnedForChannelID:ch[@"id"]?:@""];}];
        UIAction *route=[UIAction actionWithTitle:[ch[@"remoteURL"] length]?@"节目单与回看":@"线路与节目单" image:[UIImage systemImageNamed:@"list.bullet"] identifier:nil handler:^(UIAction *a){if([ch[@"remoteURL"] length])[w openEPGforChannel:ch[@"id"] name:ch[@"name"]];else[w presentRouteSheetForChannel:ch fromIndexPath:ip];}];
        UIMenu *primary=[UIMenu menuWithTitle:@"" image:nil identifier:@"channel.list.ctx.primary" options:UIMenuOptionsDisplayInline children:@[play,fav,pinAct,route]];
        NSMutableArray<UIMenuElement *> *tools=[NSMutableArray array];
        if([ch[@"remoteURL"] length]){
            [tools addObject:[UIAction actionWithTitle:@"静音预览（30 秒）" image:[UIImage systemImageNamed:@"play.rectangle"] identifier:nil handler:^(UIAction *a){[w previewChannel:ch];}]];
            [tools addObject:[UIAction actionWithTitle:@"EPG 手动匹配" image:[UIImage systemImageNamed:@"calendar"] identifier:nil handler:^(UIAction *a){[w editEPGMapping:ch];}]];
            [tools addObject:[UIAction actionWithTitle:@"备用源与频道工具" image:[UIImage systemImageNamed:@"wrench.and.screwdriver"] identifier:nil handler:^(UIAction *a){[w showRemoteTools:ch];}]];
        }
        [tools addObject:[UIAction actionWithTitle:@"电视台增强与同台多源" image:[UIImage systemImageNamed:@"sparkles.tv"] identifier:nil handler:^(UIAction *a){[w presentStationEnhancementSheetForChannel:ch sourceView:t];}]];
        UIMenu *secondary=[UIMenu menuWithTitle:@"" image:nil identifier:@"channel.list.ctx.tools" options:UIMenuOptionsDisplayInline children:tools];
        NSString *nowProg=[w.epgCache[ch[@"id"]?:@""][@"now"] isKindOfClass:NSString.class]?w.epgCache[ch[@"id"]?:@""][@"now"]:@"";
        NSString *menuTitle=nowProg.length?[NSString stringWithFormat:@"%@ · %@",ch[@"name"]?:@"频道",nowProg]:(ch[@"name"]?:@"频道操作");
        return [UIMenu menuWithTitle:menuTitle children:@[primary,secondary]];
    }];
}
- (UISwipeActionsConfiguration *)tableView:(UITableView *)t trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    NSArray *rows = [self channelsForSection:ip.section tableView:t];
    if (ip.row >= rows.count) return nil;
    NSDictionary *ch = rows[ip.row];
    NSString *cid = ch[@"id"] ?: @"";
    BOOL fav = [self.favorites containsObject:cid];
    NSString *label = fav ? @"取消收藏" : @"收藏";
    __weak typeof(self) weakSelf = self;
    UIContextualAction *action = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:label
                                                                       handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        RootViewController *owner = weakSelf;
        if (!owner) { done(NO); return; }
        if (fav) { [owner.favorites removeObject:cid]; [HostLibraryStore.shared removeFavorite:cid]; }
        else { [owner.favorites addObject:cid]; [HostLibraryStore.shared addFavorite:cid]; }
        [owner applyFilter];
        done(YES);
    }];
    action.backgroundColor = fav ? HostRaisedSurface() : [UIColor systemOrangeColor];
    UIContextualAction *epgAction = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:@"节目单"
                                                                          handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        RootViewController *owner = weakSelf;
        if (owner) [owner openEPGforChannel:cid name:ch[@"name"] ?: cid];
        done(YES);
    }];
    epgAction.backgroundColor = HostAccent();
    BOOL pinned = [HostLibraryStore.shared isPinned:cid];
    UIContextualAction *pinAction = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:(pinned ? @"取消置顶" : @"置顶")
                                                                          handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        RootViewController *owner = weakSelf;
        if (owner) [owner togglePinnedForChannelID:cid];
        done(YES);
    }];
    pinAction.backgroundColor = pinned ? HostRaisedSurface() : [UIColor systemIndigoColor];
    NSMutableArray<UIContextualAction *> *actions = [NSMutableArray arrayWithObjects:action, pinAction, epgAction, nil];
    if (self.recentsOnly) {
        UIContextualAction *removeRecent = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:@"移除记录"
                                                                                 handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            RootViewController *owner = weakSelf;
            if (!owner) { done(NO); return; }
            NSIndexSet *toRemove = [owner.recents indexesOfObjectsPassingTest:^BOOL(NSDictionary *r, NSUInteger idx, BOOL *stop) {
                return [r[@"id"] isEqualToString:cid];
            }];
            if (toRemove.count) [owner.recents removeObjectsAtIndexes:toRemove];
            [HostLibraryStore.shared replaceRecents:owner.recents];
            NSArray *groups=[owner currentCatalogGroupTitles];NSInteger selected=owner.groupControl.selectedSegmentIndex;
            BOOL recentScope=owner.recentsOnly||(selected>=0&&selected<(NSInteger)groups.count&&[groups[selected] isEqualToString:@"最近"]);
            BOOL canDiff=recentScope&&!owner.gridMode&&!owner.query.length&&!owner.catchupOnlyFilter;
            objc_setAssociatedObject(owner,&CCTVCatalogIncrementalRefreshKey,@(canDiff),OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [owner applyFilter];
            done(YES);
        }];
        [actions addObject:removeRecent];
    }
    return [UISwipeActionsConfiguration configurationWithActions:actions];
}

- (NSArray<NSString *> *)currentCatalogGroupTitles {
    return self.subscriptionCatalog
        ? @[@"全部", @"央视", @"卫视", @"地方", @"其他", @"收藏", @"最近"]
        : @[@"全部", @"央视", @"卫视", @"地方", @"教育", @"收藏", @"最近"];
}

- (void)syncGroupControlSegments {
    if (!self.groupControl) return;
    NSArray<NSString *> *titles = [self currentCatalogGroupTitles];
    NSInteger previous = self.groupControl.selectedSegmentIndex;
    if (self.groupControl.numberOfSegments != (NSInteger)titles.count) {
        [self.groupControl removeAllSegments];
        for (NSUInteger i = 0; i < titles.count; i++) {
            [self.groupControl insertSegmentWithTitle:titles[i] atIndex:i animated:NO];
        }
    } else {
        for (NSUInteger i = 0; i < titles.count; i++) {
            if (![[self.groupControl titleForSegmentAtIndex:i] isEqualToString:titles[i]]) {
                [self.groupControl setTitle:titles[i] forSegmentAtIndex:i];
            }
        }
    }
    self.groupControl.selectedSegmentIndex = (previous >= 0 && previous < (NSInteger)titles.count) ? previous : 0;
}

- (void)onGroupChanged {
    NSInteger idx = self.groupControl.selectedSegmentIndex;
    NSArray<NSString *> *titles = [self currentCatalogGroupTitles];
    NSString *selectedTitle = (idx >= 0 && idx < (NSInteger)titles.count) ? titles[idx] : @"全部";
    self.favoritesOnly = [selectedTitle isEqualToString:@"收藏"];
    self.recentsOnly = [selectedTitle isEqualToString:@"最近"];
    [self updateBottomBarSelection];
    [self configureCatalogNavigation];[self applyFilter];
}

- (void)configureCatalogNavigation {
    [self syncGroupControlSegments];
    BOOL expandedLive=[self isExpandedLivePlayerVisible];
    self.title=expandedLive?(self.channelName?:@"直播"):(self.recentsOnly?@"最近观看":(self.favoritesOnly?@"收藏频道":(self.subscriptionCatalog?@"频道":@"CCTV")));
    self.navigationItem.largeTitleDisplayMode=expandedLive?UINavigationItemLargeTitleDisplayModeNever:UINavigationItemLargeTitleDisplayModeAlways;
    self.navigationItem.searchController=nil;
    // Keep the live pages' transport and catalog controls independent of the
    // navigation bar so they remain visible when the top chrome collapses.
    self.navigationItem.leftBarButtonItem=nil;self.navigationItem.rightBarButtonItems=nil;
    BOOL hideNavigation=self.fullscreen||expandedLive;
    if(self.navigationController.topViewController==self){
        self.navigationController.navigationBar.prefersLargeTitles=!hideNavigation;
        if(self.navigationController.navigationBarHidden!=hideNavigation)
            [self.navigationController setNavigationBarHidden:hideNavigation animated:NO];
    }
    [self setNeedsStatusBarAppearanceUpdate];
    [self updateLiveResourceCapsule];
    if(self.catalogLayoutButton){self.catalogLayoutButton.accessibilityLabel=self.gridMode?@"切换列表布局":@"切换网格布局";UIButtonConfiguration *configuration=self.catalogLayoutButton.configuration;configuration.image=[UIImage systemImageNamed:self.gridMode?@"list.bullet":@"square.grid.2x2"];self.catalogLayoutButton.configuration=configuration;}
    self.catalogMoreButton.menu=[self catalogMenu];
    [self syncModernCatalogPillBarAndMiniPlayer];
    // Page actions live in the floating catalog controls (layout, AirPlay,
    // more menu) and never in the navigation bar — the bar items were
    // cleared above and stay cleared (ui-preview: 'CCTV catalog keeps page
    // actions out of the top navigation bar').
}
- (void)toggleCatalogLayout {
    CGPoint listOffset=self.table.contentOffset,gridOffset=self.channelGrid.contentOffset;
    self.gridMode=!self.gridMode;
    [NSUserDefaults.standardUserDefaults setBool:self.gridMode forKey:@"channelGridMode"];
    [self configureCatalogNavigation];
    if(self.gridMode)[self.channelGrid reloadData];
    else [self.table reloadData];
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    self.table.contentOffset=listOffset;
    self.channelGrid.contentOffset=gridOffset;
}
- (void)toggleCatalogColumns {
    CGPoint gridOffset=self.channelGrid.contentOffset;
    self.gridColumns=(self.gridColumns==3)?4:3;
    [NSUserDefaults.standardUserDefaults setInteger:self.gridColumns forKey:@"cctv.channelGridColumns.v1"];
    [self.channelGrid.collectionViewLayout invalidateLayout];
    [self.channelGrid reloadData];
    [self configureCatalogNavigation];
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    self.channelGrid.contentOffset=gridOffset;
}
- (void)toggleCurrentFavorite {
    if(!self.channelID.length)return;
    if([self.favorites containsObject:self.channelID]){[self.favorites removeObject:self.channelID];[HostLibraryStore.shared removeFavorite:self.channelID];}
    else {[self.favorites addObject:self.channelID];[HostLibraryStore.shared addFavorite:self.channelID];}
    [self configureCatalogNavigation];[self applyFilter];
}
- (void)playAdjacentChannel:(NSInteger)direction {
    // 上 / 下一个频道：在当前可见列表内循环换台（到头绕回另一端），
    // 未选台时从第一条开始；列表为空时不操作。
    if(!self.shownChannels.count)return;
    NSInteger current=[self.shownChannels indexOfObjectPassingTest:^BOOL(NSDictionary *c,NSUInteger idx,BOOL *stop){return [c[@"id"] isEqualToString:self.channelID];}];
    NSInteger next=current==NSNotFound?0:(current+direction+(NSInteger)self.shownChannels.count)%(NSInteger)self.shownChannels.count;
    if(next<0||next>=(NSInteger)self.shownChannels.count)return;
    [self selectChannel:self.shownChannels[next]];
    [self scrollCatalogToPlayingChannel];
}
- (void)scrollCatalogToPlayingChannel {
    // 回到正在播放：把列表滚到当前频道所在行；未选台或频道不在当前列表时不操作。
    if(!self.channelID.length)return;
    NSIndexPath *ip=[self indexPathForChannelID:self.channelID];
    if(!ip)return;
    if(!self.gridMode&&self.table&&!self.table.hidden)[self.table scrollToRowAtIndexPath:ip atScrollPosition:UITableViewScrollPositionMiddle animated:YES];
    else if(self.gridMode&&self.channelGrid&&!self.channelGrid.hidden){NSInteger gridIndex=[self.shownChannels indexOfObjectPassingTest:^BOOL(NSDictionary *c,NSUInteger idx,BOOL *stop){return [c[@"id"] isEqualToString:self.channelID];}];if(gridIndex!=NSNotFound)[self.channelGrid scrollToItemAtIndexPath:[NSIndexPath indexPathForItem:gridIndex inSection:0] atScrollPosition:UICollectionViewScrollPositionCenteredVertically animated:YES];}
}
- (UIMenu *)catalogMenu {
    __weak typeof(self) w=self;
    NSInteger groupIndex=self.groupControl.selectedSegmentIndex;NSString *groupName=[self selectedDynamicGroupTitle]?:(groupIndex>=0&&groupIndex<self.groupControl.numberOfSegments?[self.groupControl titleForSegmentAtIndex:groupIndex]:@"全部");
    UIAction *search=[UIAction actionWithTitle:@"搜索频道" image:[UIImage systemImageNamed:@"magnifyingglass"] identifier:@"channel.catalog.search" handler:^(UIAction *a){[w showCatalogSearch];}];
    UIAction *group=[UIAction actionWithTitle:[NSString stringWithFormat:@"频道分组 · %@",groupName] image:[UIImage systemImageNamed:@"line.3.horizontal.decrease.circle"] identifier:@"channel.catalog.groups" handler:^(UIAction *a){[w showGroupMenu];}];
    UIAction *hide=[UIAction actionWithTitle:self.playerExpanded?@"收起播放器":@"展开播放器" image:[UIImage systemImageNamed:@"play.rectangle"] identifier:@"channel.catalog.toggle-player" handler:^(UIAction *a){w.playerExpanded=!w.playerExpanded;[w configureCatalogNavigation];[w.view setNeedsLayout];}];
    UIAction *layoutList=[UIAction actionWithTitle:@"列表布局" image:[UIImage systemImageNamed:@"list.bullet"] identifier:@"channel.layout.list" handler:^(UIAction *a){if(w.gridMode)[w toggleCatalogLayout];}];layoutList.state=!self.gridMode?UIMenuElementStateOn:UIMenuElementStateOff;
    UIAction *col2=[UIAction actionWithTitle:@"2 列大预览卡" image:[UIImage systemImageNamed:@"square.grid.2x2"] identifier:@"channel.grid.columns.2" handler:^(UIAction *a){[w setCatalogGridColumns:2];}];col2.state=(self.gridMode&&self.gridColumns==2)?UIMenuElementStateOn:UIMenuElementStateOff;
    UIAction *col3=[UIAction actionWithTitle:@"3 列标准网格" image:[UIImage systemImageNamed:@"square.grid.3x3"] identifier:@"channel.grid.columns.3" handler:^(UIAction *a){[w setCatalogGridColumns:3];}];col3.state=(self.gridMode&&self.gridColumns==3)?UIMenuElementStateOn:UIMenuElementStateOff;
    UIAction *col4=[UIAction actionWithTitle:@"每行 4 列 · 紧凑网格" image:[UIImage systemImageNamed:@"square.grid.4x3.fill"] identifier:@"channel.grid.columns.toggle" handler:^(UIAction *a){[w toggleCatalogColumns];}];col4.state=(self.gridMode&&self.gridColumns==4)?UIMenuElementStateOn:UIMenuElementStateOff;
    UIAction *sortDefault=[UIAction actionWithTitle:@"按默认顺序排列" image:[UIImage systemImageNamed:@"list.number"] identifier:@"channel.sort.default" handler:^(UIAction *a){w.channelSortMode=0;[NSUserDefaults.standardUserDefaults setInteger:0 forKey:@"cctv.channelSortMode.v1"];[w configureCatalogNavigation];[w applyFilter];}];sortDefault.state=(self.channelSortMode==0)?UIMenuElementStateOn:UIMenuElementStateOff;
    UIAction *sortName=[UIAction actionWithTitle:@"按名称排序" image:[UIImage systemImageNamed:@"textformat.abc"] identifier:@"channel.sort.name" handler:^(UIAction *a){w.channelSortMode=1;[NSUserDefaults.standardUserDefaults setInteger:1 forKey:@"cctv.channelSortMode.v1"];[w configureCatalogNavigation];[w applyFilter];}];sortName.state=(self.channelSortMode==1)?UIMenuElementStateOn:UIMenuElementStateOff;
    UIAction *sortLatency=[UIAction actionWithTitle:@"按延迟最快排序" image:[UIImage systemImageNamed:@"bolt.horizontal"] identifier:@"channel.sort.latency" handler:^(UIAction *a){w.channelSortMode=2;[NSUserDefaults.standardUserDefaults setInteger:2 forKey:@"cctv.channelSortMode.v1"];[w configureCatalogNavigation];[w applyFilter];}];sortLatency.state=(self.channelSortMode==2)?UIMenuElementStateOn:UIMenuElementStateOff;
    UIAction *sortCycle=[UIAction actionWithTitle:@"循环切换排序" image:[UIImage systemImageNamed:@"arrow.up.arrow.down"] identifier:@"channel.catalog.sort" handler:^(UIAction *a){w.channelSortMode=(w.channelSortMode+1)%3;[NSUserDefaults.standardUserDefaults setInteger:w.channelSortMode forKey:@"cctv.channelSortMode.v1"];[w configureCatalogNavigation];[w applyFilter];}];
    UIAction *catchupFilter=[UIAction actionWithTitle:@"仅看支持回看" image:[UIImage systemImageNamed:@"clock.arrow.circlepath"] identifier:@"channel.catalog.catchup-only" handler:^(UIAction *a){w.catchupOnlyFilter=!w.catchupOnlyFilter;[w configureCatalogNavigation];[w applyFilter];}];catchupFilter.state=self.catchupOnlyFilter?UIMenuElementStateOn:UIMenuElementStateOff;
    UIAction *hideDead=[UIAction actionWithTitle:@"隐藏失效/超时频道" image:[UIImage systemImageNamed:@"eye.slash"] identifier:@"channel.catalog.hide-dead" handler:^(UIAction *a){[w setHideUnreachableChannelsEnabled:![w isHideUnreachableChannelsEnabled]];[w configureCatalogNavigation];[w applyFilter];}];hideDead.state=[self isHideUnreachableChannelsEnabled]?UIMenuElementStateOn:UIMenuElementStateOff;
    UIMenu *displaySub=[UIMenu menuWithTitle:@"显示与排序" image:[UIImage systemImageNamed:@"slider.horizontal.3"] identifier:@"channel.catalog.submenu.display" options:0 children:@[[UIMenu menuWithTitle:@"" image:nil identifier:@"channel.display.layout" options:UIMenuOptionsDisplayInline children:@[layoutList,col2,col3,col4]],[UIMenu menuWithTitle:@"" image:nil identifier:@"channel.display.sort" options:UIMenuOptionsDisplayInline children:@[sortDefault,sortName,sortLatency,sortCycle]],[UIMenu menuWithTitle:@"" image:nil identifier:@"channel.display.filter" options:UIMenuOptionsDisplayInline children:@[catchupFilter,hideDead]]]];
    UIAction *speedTest=[UIAction actionWithTitle:@"批量测速当前分组" image:[UIImage systemImageNamed:@"gauge.with.dots.needle.67percent"] identifier:@"channel.catalog.speedtest" handler:^(UIAction *a){[w startBatchSpeedTestForCurrentGroup];}];
    UIAction *castCenter=[UIAction actionWithTitle:@"投屏中心" image:[UIImage systemImageNamed:@"airplayvideo"] identifier:@"channel.catalog.cast.center" handler:^(UIAction *a){[w showCastingCenter];}];castCenter.subtitle=@"AirPlay / 局域网电视";
    UIAction *favorites=[UIAction actionWithTitle:self.favoritesOnly?@"显示全部频道":@"查看收藏频道" image:[UIImage systemImageNamed:@"star.fill"] identifier:nil handler:^(UIAction *a){[w clearSelectedDynamicGroupTitle];w.recentsOnly=NO;w.favoritesOnly=!w.favoritesOnly;NSUInteger favIdx=[[w currentCatalogGroupTitles] indexOfObject:@"收藏"];w.groupControl.selectedSegmentIndex=(w.favoritesOnly&&favIdx!=NSNotFound)?(NSInteger)favIdx:0;[w configureCatalogNavigation];[w applyFilter];}];
    UIAction *history=[UIAction actionWithTitle:@"最近观看" image:[UIImage systemImageNamed:@"clock"] identifier:nil handler:^(UIAction *a){[w showHistory];}];
    UIAction *manage=[UIAction actionWithTitle:@"整理收藏" image:[UIImage systemImageNamed:@"heart"] identifier:nil handler:^(UIAction *a){[w showFavoriteManager];}];
    NSMutableArray<UIMenuElement *> *tools=[NSMutableArray arrayWithObjects:speedTest,castCenter,favorites,history,manage,nil];
    if(self.subscriptionCatalog){
        UIAction *add=[UIAction actionWithTitle:@"添加订阅" image:[UIImage systemImageNamed:@"plus"] identifier:nil handler:^(UIAction *a){[w addSubscription];}];
        UIAction *manageSubs=[UIAction actionWithTitle:@"管理订阅源" image:[UIImage systemImageNamed:@"dot.radiowaves.left.and.right"] identifier:@"channel.catalog.manage-subscriptions" handler:^(UIAction *a){[w manageSubscriptions];}];
        [tools insertObject:add atIndex:1];[tools insertObject:manageSubs atIndex:2];
    }
    UIMenu *toolsSub=[UIMenu menuWithTitle:@"工具与订阅" image:[UIImage systemImageNamed:@"wrench.and.screwdriver"] identifier:@"channel.catalog.section.library" options:0 children:tools];
    NSMutableArray<UIMenuElement *> *sections=[NSMutableArray array];
    if(self.channelID.length){
        BOOL favorite=[self.favorites containsObject:self.channelID];BOOL pinned=[HostLibraryStore.shared isPinned:self.channelID];
        UIAction *playing=[UIAction actionWithTitle:@"返回正在播放" image:[UIImage systemImageNamed:@"play.circle"] identifier:nil handler:^(UIAction *a){if(!w.channelID.length)return;[w selectBottomTab:(id)w.bottomBar.arrangedSubviews[w.currentRemoteURL.length?1:0]];w.playerExpanded=YES;[w configureCatalogNavigation];[w.view setNeedsLayout];dispatch_async(dispatch_get_main_queue(),^{[w scrollCatalogToPlayingChannel];});}];
        UIAction *prevCh=[UIAction actionWithTitle:@"上一个频道" image:[UIImage systemImageNamed:@"backward.end"] identifier:@"channel.catalog.prev" handler:^(UIAction *a){[w switchToAdjacentChannel:-1];}];
        UIAction *nextCh=[UIAction actionWithTitle:@"下一个频道" image:[UIImage systemImageNamed:@"forward.end"] identifier:@"channel.catalog.next" handler:^(UIAction *a){[w switchToAdjacentChannel:1];}];
        UIAction *shot=[UIAction actionWithTitle:@"直播画面截图" image:[UIImage systemImageNamed:@"camera"] identifier:@"channel.catalog.screenshot" handler:^(UIAction *a){[w captureLivePlaybackScreenshot];}];
        UIAction *currentFavorite=[UIAction actionWithTitle:favorite?@"取消收藏当前频道":@"收藏当前频道" image:[UIImage systemImageNamed:favorite?@"star.slash":@"star.fill"] identifier:nil handler:^(UIAction *a){[w toggleCurrentFavorite];}];
        UIAction *currentPin=[UIAction actionWithTitle:pinned?@"取消置顶当前频道":@"置顶当前频道" image:[UIImage systemImageNamed:pinned?@"pin.slash":@"pin.fill"] identifier:@"channel.catalog.pin" handler:^(UIAction *a){[w togglePinnedForChannelID:w.channelID];}];
        UIAction *playbackInfo=[UIAction actionWithTitle:@"播放信息" image:[UIImage systemImageNamed:@"info.circle"] identifier:nil handler:^(UIAction *a){[w showPlaybackInfo];}];
        [sections addObject:[UIMenu menuWithTitle:@"" image:nil identifier:@"channel.catalog.section.current" options:UIMenuOptionsDisplayInline children:@[playing,hide,prevCh,nextCh,shot,currentFavorite,currentPin,playbackInfo]]];
    }else{
        [sections addObject:[UIMenu menuWithTitle:@"" image:nil identifier:@"channel.catalog.section.player" options:UIMenuOptionsDisplayInline children:@[hide]]];
    }
    [sections addObject:[UIMenu menuWithTitle:@"" image:nil identifier:@"channel.catalog.section.browse" options:UIMenuOptionsDisplayInline children:@[search,group,displaySub,toolsSub]]];
    UIAction *refresh=[UIAction actionWithTitle:self.subscriptionCatalog?@"刷新播放列表":@"刷新当前列表" image:[UIImage systemImageNamed:@"arrow.clockwise"] identifier:nil handler:^(UIAction *a){[w onPullRefresh];}];
    NSMutableArray<UIAction *> *maintActions=[NSMutableArray arrayWithObjects:refresh,nil];
    if(self.recentsOnly&&self.recents.count){UIAction *clearRecents=[UIAction actionWithTitle:@"清空最近观看记录" image:[UIImage systemImageNamed:@"trash"] identifier:@"channel.catalog.recents.clear" handler:^(UIAction *a){[w confirmClearRecentChannels];}];clearRecents.attributes=UIMenuElementAttributesDestructive;[maintActions addObject:clearRecents];}
    [sections addObject:[UIMenu menuWithTitle:@"" image:nil identifier:@"channel.catalog.section.maintenance" options:UIMenuOptionsDisplayInline children:maintActions]];
    return [UIMenu menuWithTitle:@"" children:sections];
}
- (void)confirmClearRecentChannels {
    UIAlertController *confirmation=[UIAlertController alertControllerWithTitle:@"清空最近观看"
        message:@"这会移除本机的全部直播观看记录。" preferredStyle:UIAlertControllerStyleAlert];
    [confirmation addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf=self;
    [confirmation addAction:[UIAlertAction actionWithTitle:@"清空" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action){
        [weakSelf.recents removeAllObjects];
        [HostLibraryStore.shared clearRecents];
        [weakSelf applyFilter];
    }]];
    [self presentViewController:confirmation animated:YES completion:nil];
}
- (void)showCatalogSearch {
    if(![self isExpandedLivePlayerVisible]){
        [self presentInlineChannelSearch];
        RootViewController *owner=self;
        owner.searchController.searchBar.text=owner.query;
        return;
    }
    NSString *message=self.subscriptionCatalog?@"按频道名称或编号筛选订阅频道。":@"按频道名称或编号筛选 CCTV。";
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"搜索频道" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field){field.text=self.query?:@"";field.placeholder=@"频道名称或编号";field.clearButtonMode=UITextFieldViewModeWhileEditing;field.returnKeyType=UIReturnKeySearch;}];
    __weak typeof(self) weakSelf=self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    if(self.query.length){
        [alert addAction:[UIAlertAction actionWithTitle:@"清除搜索" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action){RootViewController *owner=weakSelf;if(!owner)return;owner.query=@"";owner.searchController.searchBar.text=@"";[owner applyFilter];}]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"搜索" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action){RootViewController *owner=weakSelf;if(!owner)return;owner.query=[alert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]?:@"";owner.searchController.searchBar.text=owner.query;[owner applyFilter];}]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)showGroupMenu {
    NSArray<NSDictionary *> *categoryRows=[self playerCategoryRows];
    NSInteger selected=self.groupControl.selectedSegmentIndex;
    __weak typeof(self) weakSelf=self;
    NSMutableArray<HostGlassSheetAction *> *rows=[NSMutableArray array];
    for(NSUInteger i=0;i<self.groupControl.numberOfSegments;i++){
        NSString *group=[self.groupControl titleForSegmentAtIndex:i]?:@"全部";
        NSString *detail=(i<categoryRows.count && [categoryRows[i][@"detail"] length])?categoryRows[i][@"detail"]:nil;
        NSString *icon=@"square.grid.2x2";
        if([group containsString:@"收藏"])icon=@"star.fill";
        else if([group containsString:@"最近"])icon=@"clock.arrow.circlepath";
        else if([group containsString:@"央视"])icon=@"tv";
        else if([group containsString:@"卫视"])icon=@"antenna.radiowaves.left.and.right";
        BOOL isSel=((NSInteger)i==selected);
        [rows addObject:[HostGlassSheetAction actionWithTitle:group subtitle:nil value:detail icon:icon tint:(isSel?HostAccent():UIColor.systemBlueColor) destructive:NO selected:isSel handler:^{
            RootViewController *owner=weakSelf;if(!owner)return;
            owner.groupControl.selectedSegmentIndex=(NSInteger)i;[owner onGroupChanged];
        }]];
    }
    [HostGlassActionSheetViewController presentOn:self
                                            title:@"频道分组"
                                         subtitle:[NSString stringWithFormat:@"共 %lu 个分组 · 按频道类型快速筛选",(unsigned long)self.groupControl.numberOfSegments]
                                        badgeText:[NSString stringWithFormat:@"%lu 个分组",(unsigned long)self.groupControl.numberOfSegments]
                                       badgeColor:HostAccent()
                                         sections:@[[HostGlassSheetSection sectionWithTitle:@"选择分组" actions:rows]]
                                       sourceView:(self.catalogMoreButton?:self.view)];
}
- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {return self.shownChannels.count;}
- (CGFloat)catalogTextHeight:(NSString *)text font:(UIFont *)font width:(CGFloat)width maximumLines:(NSUInteger)maximumLines {
    if(!text.length||width<=0)return ceil(font.lineHeight);
    CGFloat maximumHeight=ceil(font.lineHeight*MAX(1,maximumLines));
    CGRect measured=[text boundingRectWithSize:CGSizeMake(width,maximumHeight) options:NSStringDrawingUsesLineFragmentOrigin|NSStringDrawingUsesFontLeading attributes:@{NSFontAttributeName:font} context:nil];
    return MIN(maximumHeight,MAX(ceil(font.lineHeight),ceil(measured.size.height)));
}
- (NSUInteger)sourceCountForChannel:(NSDictionary *)channel {
    if (![channel isKindOfClass:NSDictionary.class]) return 0;
    if ([channel[@"remoteURL"] length]) {
        NSMutableSet<NSString *> *urls = [NSMutableSet set];
        NSSet *disabled=[NSSet setWithArray:[NSUserDefaults.standardUserDefaults arrayForKey:@"disabledSubscriptions"]?:@[]];
        NSString *primary = [self stableURLKey:channel[@"remoteURL"]];
        if (primary.length && CCTVCatchupSourceEnabled(channel,disabled)) [urls addObject:primary];
        [self ensureChannelLookupIndexes];
        NSString *groupKey = CCTVRouteGroupKey(channel);
        for (NSDictionary *candidate in self.channelIndexByGroupKey[groupKey]) {
            if(!CCTVCatchupSourceEnabled(candidate,disabled))continue;
            NSString *k = [self stableURLKey:candidate[@"remoteURL"]];
            if (k.length) [urls addObject:k];
        }
        return urls.count;
    }
    return [channel[@"routes"] isKindOfClass:NSArray.class] ? [channel[@"routes"] count] : 0;
}
- (NSDictionary *)catchupChannelForChannel:(NSDictionary *)channel {
    if (![channel isKindOfClass:NSDictionary.class]) return nil;
    NSSet *disabled=[NSSet setWithArray:[NSUserDefaults.standardUserDefaults arrayForKey:@"disabledSubscriptions"]?:@[]];
    if ([channel[@"catchupSource"] isKindOfClass:NSString.class] && [channel[@"catchupSource"] length] > 0 && CCTVCatchupSourceEnabled(channel,disabled)) return channel;
    if (![channel[@"remoteURL"] length]) return nil;
    return [self anyCatchupChannelForStation:channel];
}
- (UIFont *)catalogCardTitleFont {
    NSString *cat = self.traitCollection.preferredContentSizeCategory ?: @"";
    if (!self.cachedCatalogTitleFont || ![self.cachedCatalogFontCategory isEqualToString:cat]) {
        self.cachedCatalogFontCategory = cat;
        self.cachedCatalogTitleFont = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption1] scaledFontForFont:[UIFont systemFontOfSize:13 weight:UIFontWeightSemibold] compatibleWithTraitCollection:self.traitCollection];
        self.cachedCatalogSubtitleFont = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption2] scaledFontForFont:[UIFont systemFontOfSize:11] compatibleWithTraitCollection:self.traitCollection];
    }
    return self.cachedCatalogTitleFont;
}
- (UIFont *)catalogCardSubtitleFont {
    [self catalogCardTitleFont];
    return self.cachedCatalogSubtitleFont;
}
- (NSDictionary *)anyCatchupChannelForStation:(NSDictionary *)channel {
    if (![channel isKindOfClass:NSDictionary.class]) return nil;
    NSSet *disabled=[NSSet setWithArray:[NSUserDefaults.standardUserDefaults arrayForKey:@"disabledSubscriptions"]?:@[]];
    if ([channel[@"catchupSource"] isKindOfClass:NSString.class] && [channel[@"catchupSource"] length] > 0 && [channel[@"remoteURL"] length] && CCTVCatchupSourceEnabled(channel,disabled)) return channel;
    [self ensureChannelLookupIndexes];
    NSString *groupKey = CCTVRouteGroupKey(channel);
    if (groupKey.length) {
        for(NSDictionary *candidate in self.catchupIndexByGroupKey[groupKey]) {
            if(CCTVCatchupSourceEnabled(candidate,disabled) && CCTVCatchupIdentityCompatible(channel,candidate))return candidate;
        }
    }
    NSString *canonical = [ProfileStore canonicalStationIDForChannel:channel];
    if (canonical.length) {
        for(NSDictionary *candidate in self.catchupIndexByCanonical[canonical]) {
            if(CCTVCatchupSourceEnabled(candidate,disabled) && CCTVCatchupIdentityCompatible(channel,candidate))return candidate;
        }
    }
    return nil;
}
- (NSDictionary *)nativeFallbackChannelForChannel:(NSDictionary *)channel {
    if (![channel isKindOfClass:NSDictionary.class] || !CCTVBoolPreference(@"nativeChannelsEnabled", YES)) return nil;
    if (![channel[@"remoteURL"] length] && ![ProfileStore isHTTP:channel[@"id"]]) return channel;
    NSString *officialID = [self epgIDForChannel:channel];
    if (officialID.length) {
        NSDictionary *matched = [self channelWithID:officialID];
        if (matched && ![matched[@"remoteURL"] length] && ![ProfileStore isHTTP:matched[@"id"]]) return matched;
    }
    NSString *canonical = [ProfileStore canonicalStationIDForChannel:channel];
    if (canonical.length) {
        NSDictionary *matched = [self channelWithID:canonical];
        if (matched && ![matched[@"remoteURL"] length] && ![ProfileStore isHTTP:matched[@"id"]]) return matched;
    }
    return nil;
}
- (BOOL)channelSupportsCatchup:(NSDictionary *)channel {
    if (![channel isKindOfClass:NSDictionary.class]) return NO;
    if ([self catchupChannelForChannel:channel] != nil) return YES;
    return ![channel[@"remoteURL"] length];
}
- (NSString *)catalogSubtitleForChannel:(NSDictionary *)channel {
    NSString *cached=self.epgCache[channel[@"id"]][@"now"];
    NSString *base=[cached isKindOfClass:NSString.class]&&cached.length?cached:([channel[@"group"] isKindOfClass:NSString.class]?channel[@"group"]:@"");
    NSMutableArray<NSString *> *tags=[NSMutableArray array];
    base=[[base componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "];
    if([base isEqualToString:channel[@"name"]])base=@"";
    NSUInteger sourceCount=[self sourceCountForChannel:channel];
    if(sourceCount>1)[tags addObject:[NSString stringWithFormat:@"%lu源",(unsigned long)sourceCount]];
    if([channel[@"remoteURL"] length] && [self channelSupportsCatchup:channel])[tags insertObject:@"回看" atIndex:0];
    else if(![channel[@"remoteURL"] length] && [self channelSupportsCatchup:channel])[tags insertObject:@"时移回看" atIndex:0];
    NSString *meta=[tags componentsJoinedByString:@" · "];
    if(!base.length)return meta;
    return meta.length?[NSString stringWithFormat:@"%@\n%@",base,meta]:base;
}

static CGFloat CCTVChannelHeaderHeight(CGFloat width, UIFont *font) {
    return MAX(ceil(font.lineHeight*2)+36,MIN(92,floor(width*.70)));
}

- (CGSize)collectionView:(UICollectionView *)collectionView layout:(UICollectionViewLayout *)layout sizeForItemAtIndexPath:(NSIndexPath *)ip {
    UICollectionViewFlowLayout *flow=[layout isKindOfClass:UICollectionViewFlowLayout.class]?(id)layout:nil;
    NSInteger preferred=(self.gridColumns==2||self.gridColumns==3)?self.gridColumns:4;
    CGFloat minimumWidth=MAX(104,[self catalogCardSubtitleFont].pointSize*9);
    UIEdgeInsets inset=flow?flow.sectionInset:UIEdgeInsetsZero;
    CGFloat spacing=flow?flow.minimumInteritemSpacing:6;
    // T14/U07: 先扣左右 inset，再按可用宽算列数；否则算出的 itemWidth
    // 会小于 minimumWidth（窄屏上 320pt 宽、96pt 最小宽时 3 列得 94pt）。
    CGFloat available=collectionView.bounds.size.width-inset.left-inset.right;
    NSInteger columns=MAX(1,MIN(preferred,(NSInteger)((available+spacing)/(minimumWidth+spacing))));
    CGFloat itemWidth=floor(MAX(1,(collectionView.bounds.size.width-inset.left-inset.right-(columns-1)*spacing)/columns));
    UIFont *titleFont=[self catalogCardTitleFont];
    UIFont *subtitleFont=[self catalogCardSubtitleFont];
    NSDictionary *channel=ip.item>=0&&ip.item<self.shownChannels.count?self.shownChannels[ip.item]:@{};
    NSString *cid=[channel[@"id"] isKindOfClass:NSString.class]?channel[@"id"]:@"";
    NSString *name=[channel[@"name"] isKindOfClass:NSString.class]?channel[@"name"]:cid;
    // Two reserved lines keep EPG updates out of the sizing and source lookup path.
    static NSCache<NSString *, NSValue *> *sizeCache=nil;
    static dispatch_once_t sizeCacheOnce;
    dispatch_once(&sizeCacheOnce,^{
        sizeCache=[NSCache new];
        sizeCache.countLimit=4096;
    });
    NSString *cacheKey=[NSString stringWithFormat:@"%ld|%ld|%.1f|%.1f|%lu:%@",(long)itemWidth,(long)columns,titleFont.pointSize,subtitleFont.pointSize,(unsigned long)name.length,name];
    NSValue *cached=[sizeCache objectForKey:cacheKey];
    if(cached)return cached.CGSizeValue;
    CGFloat labelWidth=MAX(1,itemWidth-16);
    CGFloat titleHeight=[self catalogTextHeight:name font:titleFont width:labelWidth maximumLines:2];
    CGFloat height=CCTVChannelHeaderHeight(itemWidth,titleFont)+titleHeight+ceil(subtitleFont.lineHeight)*2+18;
    CGSize result=CGSizeMake(itemWidth,height);
    [sizeCache setObject:[NSValue valueWithCGSize:result] forKey:cacheKey];
    return result;
}
- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)ip {
    UICollectionViewCell *cell=[collectionView dequeueReusableCellWithReuseIdentifier:@"channel.card" forIndexPath:ip];
    if(ip.item<0||ip.item>=(NSInteger)self.shownChannels.count)return cell;
    NSDictionary *ch=self.shownChannels[ip.item];
    HostStyleGlassCard(cell.contentView,16);
    const NSInteger posterTag=4101,logoTag=4102,brandTag=4103,numberTag=4104,titleTag=4105,subtitleTag=4106,selectedTag=4107,previewTag=4108,telemetryTag=4109,favBadgeTag=4112,pinBadgeTag=4113,progressTrackTag=4114;
    UIView *poster=[cell.contentView viewWithTag:posterTag];UIImageView *logo=(UIImageView *)[cell.contentView viewWithTag:logoTag];UILabel *brand=(UILabel *)[cell.contentView viewWithTag:brandTag];UILabel *number=(UILabel *)[cell.contentView viewWithTag:numberTag];UILabel *title=(UILabel *)[cell.contentView viewWithTag:titleTag];UILabel *subtitle=(UILabel *)[cell.contentView viewWithTag:subtitleTag];UIImageView *selectedMark=(UIImageView *)[cell.contentView viewWithTag:selectedTag];UIImageView *previewView=(UIImageView *)[cell.contentView viewWithTag:previewTag];UILabel *telemetryBadge=(UILabel *)[cell.contentView viewWithTag:telemetryTag];
    if(!poster){poster=[[UIView alloc] initWithFrame:CGRectZero];poster.tag=posterTag;poster.autoresizingMask=UIViewAutoresizingFlexibleWidth;poster.backgroundColor=HostCard();poster.layer.cornerRadius=11;poster.layer.cornerCurve=kCACornerCurveContinuous;poster.clipsToBounds=YES;[cell.contentView addSubview:poster];
        previewView=[UIImageView new];previewView.tag=previewTag;previewView.contentMode=UIViewContentModeScaleAspectFill;previewView.clipsToBounds=YES;previewView.alpha=0.40;previewView.hidden=YES;previewView.accessibilityIdentifier=@"channel.card.preview";[poster addSubview:previewView];
        logo=[UIImageView new];logo.tag=logoTag;logo.autoresizingMask=UIViewAutoresizingFlexibleWidth;logo.contentMode=UIViewContentModeScaleAspectFit;[poster addSubview:logo];
        brand=[UILabel new];brand.tag=brandTag;brand.textAlignment=NSTextAlignmentCenter;brand.font=[[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:14 weight:UIFontWeightSemibold]];brand.adjustsFontForContentSizeCategory=YES;brand.textColor=HostText();brand.autoresizingMask=UIViewAutoresizingFlexibleWidth;brand.numberOfLines=2;[poster addSubview:brand];
        number=[UILabel new];number.tag=numberTag;number.font=[UIFont monospacedDigitSystemFontOfSize:9 weight:UIFontWeightMedium];number.textColor=HostSecondaryText();[poster addSubview:number];
        telemetryBadge=[UILabel new];telemetryBadge.tag=telemetryTag;telemetryBadge.font=[UIFont monospacedDigitSystemFontOfSize:8.5 weight:UIFontWeightSemibold];telemetryBadge.textAlignment=NSTextAlignmentRight;telemetryBadge.textColor=HostSecondaryText();telemetryBadge.hidden=YES;telemetryBadge.accessibilityIdentifier=@"channel.card.telemetry";[poster addSubview:telemetryBadge];
        title=[UILabel new];title.tag=titleTag;title.autoresizingMask=UIViewAutoresizingFlexibleWidth;title.adjustsFontForContentSizeCategory=YES;title.numberOfLines=2;title.lineBreakMode=NSLineBreakByTruncatingTail;[cell.contentView addSubview:title];
        subtitle=[UILabel new];subtitle.tag=subtitleTag;subtitle.autoresizingMask=UIViewAutoresizingFlexibleWidth;subtitle.adjustsFontForContentSizeCategory=YES;subtitle.numberOfLines=2;subtitle.lineBreakMode=NSLineBreakByTruncatingTail;subtitle.textColor=HostSecondaryText();[cell.contentView addSubview:subtitle];
        selectedMark=[UIImageView new];selectedMark.tag=selectedTag;selectedMark.contentMode=UIViewContentModeScaleAspectFit;selectedMark.image=[UIImage systemImageNamed:@"waveform.circle.fill"];selectedMark.tintColor=HostAccent();selectedMark.backgroundColor=UIColor.clearColor;selectedMark.layer.cornerRadius=9;selectedMark.clipsToBounds=YES;[poster addSubview:selectedMark];}
    UIImageView *favBadge=(UIImageView *)[poster viewWithTag:favBadgeTag];
    if(!favBadge){favBadge=[[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"star.fill"]];favBadge.tag=favBadgeTag;favBadge.contentMode=UIViewContentModeScaleAspectFit;favBadge.tintColor=UIColor.systemOrangeColor;favBadge.accessibilityIdentifier=@"channel.card.fav-badge";[poster addSubview:favBadge];}
    UIImageView *pinBadge=(UIImageView *)[poster viewWithTag:pinBadgeTag];
    if(!pinBadge){pinBadge=[[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"pin.fill"]];pinBadge.tag=pinBadgeTag;pinBadge.contentMode=UIViewContentModeScaleAspectFit;pinBadge.tintColor=HostAccent();pinBadge.accessibilityIdentifier=@"channel.card.pin-badge";[poster addSubview:pinBadge];}
    title.font=[self catalogCardTitleFont];subtitle.font=[self catalogCardSubtitleFont];
    CGFloat width=cell.contentView.bounds.size.width;
    CGFloat posterHeight=CCTVChannelHeaderHeight(width,title.font);
    NSString *channelID=[ch[@"id"] isKindOfClass:NSString.class]?ch[@"id"]:@"";
    NSString *name=[ch[@"name"] isKindOfClass:NSString.class]?ch[@"name"]:([ch[@"id"] isKindOfClass:NSString.class]?ch[@"id"]:@"");
    BOOL selected=[channelID isEqualToString:self.channelID];
    BOOL isFav=[self.favorites containsObject:channelID];
    BOOL isPinned=[HostLibraryStore.shared isPinned:channelID];
    NSString *xmlSource=[ProfileStore epgSourceForChannel:ch];
    if(xmlSource.length && !self.epgCache[channelID])[self cacheXMLRows:[[XMLTVStore shared] cachedRowsForSource:xmlSource channel:[ProfileStore epgIDForChannel:ch]] channel:channelID];
    NSString *titleText=name;
    NSString *subtitleText=[self catalogSubtitleForChannel:ch];
    NSString *logoURL=[ch[@"logo"] isKindOfClass:NSString.class]?ch[@"logo"]:@"";
    BOOL showChannelLogo=[ProfileStore isChannelLogoEnabledForChannel:ch];
    if(showChannelLogo && !logoURL.length){
        NSString *canonical=[ProfileStore canonicalStationIDForChannel:ch];
        showChannelLogo=[UIImage imageNamed:[@"ChannelLogo_" stringByAppendingString:channelID]]!=nil ||
            (canonical.length && [UIImage imageNamed:[@"ChannelLogo_" stringByAppendingString:canonical]]!=nil);
    }
    CGFloat labelWidth=MAX(1,width-16);
    CGFloat titleHeight=[self catalogTextHeight:titleText font:title.font width:labelWidth maximumLines:2];
    CGFloat headerHeight=showChannelLogo?posterHeight:posterHeight+titleHeight;
    poster.frame=CGRectMake(4,4,MAX(1,width-8),headerHeight);
    poster.backgroundColor=selected?HostSelectedSurface():[HostSecondaryText() colorWithAlphaComponent:.06];
    poster.layer.borderWidth=0;
    CGFloat inner=CGRectGetWidth(poster.bounds);
    logo.frame=CGRectMake(10,18,MAX(1,inner-20),headerHeight-36);
    logo.hidden=!showChannelLogo;
    brand.hidden=showChannelLogo;
    brand.text=titleText;
    brand.font=title.font;
    brand.textColor=selected?HostAccent():HostText();
    brand.frame=CGRectMake(4,18,labelWidth,headerHeight-36);
    number.frame=CGRectMake(6,headerHeight-16,28,12);
    selectedMark.frame=CGRectMake(MAX(2,inner-20),3,16,16);
    selectedMark.hidden=!selected;
    selectedMark.tintColor=HostAccent();
    [selectedMark.layer removeAnimationForKey:@"cardLivePulse"];
    if(selected && !UIAccessibilityIsReduceMotionEnabled()){
        CABasicAnimation *pulse=[CABasicAnimation animationWithKeyPath:@"opacity"];
        pulse.fromValue=@(1.0);pulse.toValue=@(0.45);pulse.duration=0.9;pulse.autoreverses=YES;pulse.repeatCount=HUGE_VALF;
        [selectedMark.layer addAnimation:pulse forKey:@"cardLivePulse"];
    }
    favBadge.hidden=!isFav;
    favBadge.frame=CGRectMake(5,4,12,12);
    pinBadge.hidden=!isPinned;
    pinBadge.frame=CGRectMake(isFav?19:5,4,12,12);
    title.hidden=!showChannelLogo;
    title.text=titleText;
    title.frame=CGRectMake(8,posterHeight+7,labelWidth,titleHeight);
    CGFloat subtitleTop=posterHeight+titleHeight+10;
    NSArray<NSString *> *lines=[subtitleText componentsSeparatedByString:@"\n"];
    NSDictionary *schedule=self.epgCache[channelID];
    double start=[schedule[@"programStart"] isKindOfClass:NSNumber.class]?[schedule[@"programStart"] doubleValue]:0;
    double end=[schedule[@"programEnd"] isKindOfClass:NSNumber.class]?[schedule[@"programEnd"] doubleValue]:0;
    double now=NSDate.date.timeIntervalSince1970;
    BOOL timed=start>0 && start<=now && now<end && isfinite(end) && [schedule[@"now"] length];
    NSString *firstSub=lines.firstObject?:@"";
    if(timed){
        NSInteger remMin=MAX(1,(NSInteger)ceil((end-now)/60.0));
        if(firstSub.length && ![firstSub containsString:@"剩"])firstSub=[NSString stringWithFormat:@"%@ · 剩%ldm",firstSub,(long)remMin];
    }
    subtitle.text=firstSub;
    subtitle.numberOfLines=lines.count>1?1:2;
    CGFloat lineHeight=ceil(subtitle.font.lineHeight);
    subtitle.frame=CGRectMake(8,subtitleTop,labelWidth,lineHeight*subtitle.numberOfLines);
    UILabel *metadata=(UILabel *)[cell.contentView viewWithTag:4110];
    if(!metadata){
        metadata=[UILabel new];metadata.tag=4110;
        [cell.contentView addSubview:metadata];
    }
    metadata.hidden=lines.count<2;
    metadata.text=lines.lastObject;
    metadata.font=subtitle.font;
    metadata.textColor=HostSecondaryText();
    metadata.frame=CGRectMake(8,subtitleTop+lineHeight+1,labelWidth,lineHeight);
    UIView *progressTrack=[poster viewWithTag:progressTrackTag];
    UIView *progress=[poster viewWithTag:4111];
    if(timed){
        if(!progressTrack){progressTrack=[UIView new];progressTrack.tag=progressTrackTag;progressTrack.layer.cornerRadius=1.25;[poster addSubview:progressTrack];}
        if(!progress){progress=[UIView new];progress.tag=4111;progress.layer.cornerRadius=1.25;[poster addSubview:progress];}
        progressTrack.backgroundColor=[HostSecondaryText() colorWithAlphaComponent:0.18];
        progressTrack.frame=CGRectMake(8,headerHeight-4,MAX(0,inner-16),2.5);
        progress.backgroundColor=selected?HostAccent():[HostAccent() colorWithAlphaComponent:0.65];
        progress.frame=CGRectMake(8,headerHeight-4,MAX(0,inner-16)*(now-start)/(end-start),2.5);
    }
    progressTrack.hidden=!timed;
    progress.hidden=!timed;
    logo.image=nil;logo.backgroundColor=UIColor.clearColor;logo.layer.cornerRadius=0;logo.clipsToBounds=NO;
    logo.accessibilityIdentifier=nil;
    if(showChannelLogo && logoURL.length){[self loadLogo:logoURL into:logo];}
    else if(showChannelLogo){
        logo.image=CCTVChannelLogoImage(ch);
        logo.accessibilityIdentifier=[@"channel-logo:" stringByAppendingString:channelID];
        BOOL dark=CCTVChannelNeedsDarkLogoBacking(ch,channelID);
        logo.backgroundColor=dark?[UIColor colorWithWhite:.10 alpha:1]:UIColor.clearColor;
        logo.layer.cornerRadius=dark?5:0;logo.clipsToBounds=dark;
    }
    BOOL showPreview=[ProfileStore isChannelPreviewEnabledForChannel:ch];
    UIImage *previewImg=showPreview?[self previewImageForChannel:ch]:nil;
    previewView.hidden=(previewImg==nil);previewView.frame=poster.bounds;
    previewView.image=previewImg;
    BOOL showTelemetry=[ProfileStore isChannelTelemetryEnabledForChannel:ch];
    telemetryBadge.hidden=!showTelemetry;
    if(showTelemetry){
        UIColor *tColor=nil;NSString *tText=[self telemetryBadgeTextForChannel:ch color:&tColor];
        telemetryBadge.text=tText;telemetryBadge.textColor=tColor?:HostSecondaryText();
        telemetryBadge.frame=CGRectMake(34,headerHeight-16,MAX(1,inner-39),12);
        if(!collectionView.isDragging && !collectionView.isDecelerating)[self probeTelemetryForChannel:ch];
    }else{
        telemetryBadge.text=nil;
    }
    number.text=[NSString stringWithFormat:@"%03lu",(unsigned long)ip.item+1];title.textColor=selected?HostAccent():HostText();cell.contentView.backgroundColor=selected?HostSelectedSurface():HostCard();
    cell.contentView.layer.borderWidth=selected?1.2:0;
    HostSetLayerBorderColor(cell.contentView,[HostAccent() colorWithAlphaComponent:.45]);
    cell.accessibilityIdentifier=[@"channel-card-" stringByAppendingString:channelID];cell.accessibilityLabel=name;cell.accessibilityValue=[self telemetryAccessibilityValueForChannel:ch selected:selected];cell.accessibilityHint=@"轻点播放，长按选择线路与节目单";
    if(!self.epgCache[channelID] && !collectionView.isDragging && !collectionView.isDecelerating){[self loadEPGForChannel:channelID channel:ch section:ip];}return cell;
}
- (void)collectionView:(UICollectionView *)collectionView didHighlightItemAtIndexPath:(NSIndexPath *)ip { UICollectionViewCell *c=[collectionView cellForItemAtIndexPath:ip]; if(!c||UIAccessibilityIsReduceMotionEnabled())return; [UIView animateWithDuration:0.10 delay:0 usingSpringWithDamping:0.78 initialSpringVelocity:0.25 options:UIViewAnimationOptionBeginFromCurrentState|UIViewAnimationOptionAllowUserInteraction animations:^{c.transform=CGAffineTransformMakeScale(0.968,0.968);} completion:nil]; }
- (void)collectionView:(UICollectionView *)collectionView didUnhighlightItemAtIndexPath:(NSIndexPath *)ip { UICollectionViewCell *c=[collectionView cellForItemAtIndexPath:ip]; if(!c)return; [UIView animateWithDuration:0.24 delay:0 usingSpringWithDamping:0.74 initialSpringVelocity:0.25 options:UIViewAnimationOptionBeginFromCurrentState|UIViewAnimationOptionAllowUserInteraction animations:^{c.transform=CGAffineTransformIdentity;} completion:nil]; }
- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)ip { if(ip.item<0||ip.item>=(NSInteger)self.shownChannels.count)return;HostAnimateSelection([collectionView cellForItemAtIndexPath:ip]);[self selectChannel:self.shownChannels[ip.item]]; }
- (UIContextMenuConfiguration *)collectionView:(UICollectionView *)collectionView contextMenuConfigurationForItemAtIndexPath:(NSIndexPath *)ip point:(CGPoint)point {
    if(ip.item<0||ip.item>=(NSInteger)self.shownChannels.count)return nil;
    NSDictionary *ch=self.shownChannels[ip.item];__weak typeof(self) w=self;
    return [UIContextMenuConfiguration configurationWithIdentifier:ch[@"id"] previewProvider:nil actionProvider:^UIMenu *(NSArray *suggested){
        BOOL favorite=[w.favorites containsObject:ch[@"id"]];
        BOOL pinned=[HostLibraryStore.shared isPinned:ch[@"id"]?:@""];
        NSString *nowShow=[w.epgCache[ch[@"id"]][@"now"] isKindOfClass:NSString.class]?w.epgCache[ch[@"id"]][@"now"]:@"";
        NSString *menuTitle=nowShow.length?[NSString stringWithFormat:@"%@ · %@",ch[@"name"]?:@"频道",nowShow]:(ch[@"name"]?:@"频道");
        UIAction *playNow=[UIAction actionWithTitle:@"立即播放" image:[UIImage systemImageNamed:@"play.fill"] identifier:nil handler:^(UIAction *a){[w selectChannel:ch];}];
        UIAction *epgAction=[UIAction actionWithTitle:@"节目单与回看" image:[UIImage systemImageNamed:@"clock.arrow.circlepath"] identifier:nil handler:^(UIAction *a){[w openEPGforChannel:ch[@"id"] name:ch[@"name"]];}];
        UIAction *route=[UIAction actionWithTitle:[ch[@"remoteURL"] length]?@"备用源与频道工具":@"线路与节目单" image:[UIImage systemImageNamed:[ch[@"remoteURL"] length]?@"wrench.and.screwdriver":@"antenna.radiowaves.left.and.right"] identifier:nil handler:^(UIAction *a){if([ch[@"remoteURL"] length])[w showRemoteTools:ch];else[w presentRouteSheetForChannel:ch fromIndexPath:nil];}];
        UIAction *fav=[UIAction actionWithTitle:favorite?@"取消收藏":@"收藏频道" image:[UIImage systemImageNamed:favorite?@"star.slash":@"star.fill"] identifier:nil handler:^(UIAction *a){if(favorite){[w.favorites removeObject:ch[@"id"]];[HostLibraryStore.shared removeFavorite:ch[@"id"]];}else{[w.favorites addObject:ch[@"id"]];[HostLibraryStore.shared addFavorite:ch[@"id"]];}[w configureCatalogNavigation];[w applyFilter];}];
        UIAction *pin=[UIAction actionWithTitle:pinned?@"取消置顶":@"置顶频道" image:[UIImage systemImageNamed:pinned?@"pin.slash":@"pin.fill"] identifier:nil handler:^(UIAction *a){[w togglePinnedForChannelID:ch[@"id"]?:@""];}];
        UIMenu *primaryGroup=[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[playNow,epgAction,route,fav,pin]];
        NSMutableArray<UIAction *> *extra=[NSMutableArray array];
        [extra addObject:[UIAction actionWithTitle:@"电视台增强与同台多源" image:[UIImage systemImageNamed:@"sparkles.tv"] identifier:nil handler:^(UIAction *a){[w presentStationEnhancementSheetForChannel:ch sourceView:collectionView];}]];
        if([ch[@"remoteURL"] length]){
            [extra addObject:[UIAction actionWithTitle:@"静音预览（30 秒）" image:[UIImage systemImageNamed:@"play.rectangle"] identifier:nil handler:^(UIAction *a){[w previewChannel:ch];}]];
            [extra addObject:[UIAction actionWithTitle:@"EPG 手动匹配" image:[UIImage systemImageNamed:@"calendar"] identifier:nil handler:^(UIAction *a){[w editEPGMapping:ch];}]];
        }
        UIMenu *secondaryGroup=[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:extra];
        return [UIMenu menuWithTitle:menuTitle children:@[primaryGroup,secondaryGroup]];
    }];
}
- (void)selectChannel:(NSDictionary *)ch {
    // Repeated taps on an active/connecting channel must not restart VDN/DRM.
    BOOL sameChannel=[ch[@"id"] isEqualToString:self.channelID];
    BOOL activeNative=self.currentPlayer && !self.nativePlaybackFailed && ![ch[@"remoteURL"] length] && (self.firstRender || self.watchdog.isValid);
    BOOL activeRemote=([ch[@"remoteURL"] isEqualToString:self.currentRemoteURL]) && (self.remotePlaybackWanted || self.playbackReadiness);
    if(sameChannel && (activeNative || activeRemote)) {
        self.selectionVersion++;self.playerTabs.selectedSegmentIndex=1;[self selectPlayerPanel];self.playerExpanded=YES;[self configureCatalogNavigation];[self.view setNeedsLayout];return;
    }
    // Coalesce rapid taps without the previous fixed 80 ms delay.
    NSTimeInterval selectedAt=CACurrentMediaTime();NSUInteger selection=++self.selectionVersion;NSString *selectionTraceID=NSUUID.UUID.UUIDString.lowercaseString;self.currentPlaybackTraceID=selectionTraceID;self.playbackIntentVersion++;[self.playbackReadiness cancel];[self stopPreview];
    BOOL remote=[ch[@"remoteURL"] length]||[ProfileStore isHTTP:ch[@"id"]];
    NSMutableDictionary *selectionFields=[@{@"input_type":remote?@"subscription":@"cctv", @"selection_generation":@(selection), @"channel_id_kind":remote?@"http_url":@"sdk_channel_id", @"correlation_id":selectionTraceID} mutableCopy];
    if(remote)[selectionFields addEntriesFromDictionary:CCTVDiagnosticURLFields([NSURL URLWithString:ch[@"remoteURL"]?:ch[@"id"]?:@""])];
    else if([ch[@"id"] isKindOfClass:NSString.class]&&[ch[@"id"] length]<=128)selectionFields[@"sdk_channel_id"]=ch[@"id"];
    if(RuntimeDiagnostics.shared.enabled){
        NSArray *subscriptionSources=[ch[@"subscriptionSources"] isKindOfClass:NSArray.class]?ch[@"subscriptionSources"]:@[];
        selectionFields[@"subscription_source_count"]=@(subscriptionSources.count);
        NSMutableArray *sourceFingerprints=[NSMutableArray array];
        for(id source in subscriptionSources){if(sourceFingerprints.count>=8)break;if([source isKindOfClass:NSString.class]){NSDictionary *fields=CCTVDiagnosticURLFields([NSURL URLWithString:source]);NSString *fingerprint=fields[@"source_route_fingerprint"];if(fingerprint.length)[sourceFingerprints addObject:fingerprint];}}
        if(sourceFingerprints.count)selectionFields[@"subscription_source_fingerprints"]=sourceFingerprints;
    }
    [RuntimeDiagnostics.shared recordEvent:@"channel_selected" category:@"playback" fields:selectionFields];
    self.playerTabs.selectedSegmentIndex=1;[self selectPlayerPanel];self.playerExpanded=YES;
    dispatch_async(dispatch_get_main_queue(),^{
        if(selection!=self.selectionVersion){[RuntimeDiagnostics.shared recordEvent:@"channel_selection_superseded" category:@"playback" fields:@{@"correlation_id":selectionTraceID, @"selection_generation":@(selection), @"current_selection_generation":@(self.selectionVersion)}];return;}
        [self rememberChannel:ch];if(CCTVBoolPreference(@"rememberLastChannel",YES))[NSUserDefaults.standardUserDefaults setObject:ch forKey:@"lastChannel"];
        self.selectionRequestedAt=selectedAt;[self routePlayback:ch];[self configureCatalogNavigation];[self.view setNeedsLayout];
    });
}
- (void)routePlayback:(NSDictionary *)ch {
    if([ch[@"remoteURL"] length]||[ProfileStore isHTTP:ch[@"id"]]){NSMutableDictionary *remote=[ch mutableCopy];if(![remote[@"remoteURL"] length])remote[@"remoteURL"]=remote[@"id"];[self playRemote:remote];}
    else [self playChannel:ch route:nil];
}

- (NSArray *)visibleRecents {NSSet *ids=[NSSet setWithArray:[self.allChannels valueForKey:@"id"]?:@[]];return [self.recents filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *r,NSDictionary *b){return [ids containsObject:r[@"id"]];}]];}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)t {
    (void)t;
    return 1;
}

- (NSString *)tableView:(UITableView *)t titleForHeaderInSection:(NSInteger)s {
    (void)t; (void)s;
    return nil;
}
- (void)tableView:(UITableView *)t willDisplayHeaderView:(UIView *)view forSection:(NSInteger)s {
    HostStyleSectionHeaderView(view);
}

- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s {
    (void)t; (void)s;
    return (NSInteger)self.shownChannels.count;
}

- (NSArray<NSDictionary *> *)channelsForSection:(NSInteger)section tableView:(UITableView *)t {
    (void)section; (void)t;
    return self.shownChannels;
}

- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)ip {
    static NSString *reuse = @"channel.list";
    UITableViewCell *cell = [t dequeueReusableCellWithIdentifier:reuse];
    if (!cell) {
        cell = [[CCTVChannelListCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuse];
        cell.backgroundColor = HostCard();
        cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
        cell.textLabel.adjustsFontForContentSizeCategory=YES;cell.textLabel.numberOfLines=1;cell.textLabel.lineBreakMode=NSLineBreakByTruncatingTail;
        cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
        cell.detailTextLabel.adjustsFontForContentSizeCategory=YES;cell.detailTextLabel.numberOfLines=2;cell.detailTextLabel.lineBreakMode=NSLineBreakByTruncatingTail;
        cell.detailTextLabel.textColor = HostSecondaryText();
        cell.imageView.contentMode=UIViewContentModeScaleAspectFit;cell.separatorInset=UIEdgeInsetsMake(0,80,0,0);cell.preservesSuperviewLayoutMargins=NO;
        UIView *selected = [[UIView alloc] init];
        selected.backgroundColor = HostSelectedSurface();
        cell.selectedBackgroundView = selected;
    }
    NSArray<NSDictionary *> *rows = [self channelsForSection:ip.section tableView:t];
    if (ip.row < 0 || ip.row >= (NSInteger)rows.count) return cell;
    NSDictionary *ch = rows[(NSUInteger)ip.row];
    NSString *cid = [ch[@"id"] isKindOfClass:NSString.class] ? ch[@"id"] : @"";
    BOOL playing = [cid isEqualToString:self.channelID];
    NSString *title = [ch[@"name"] isKindOfClass:NSString.class] ? ch[@"name"] : cid;
    if ([self.favorites containsObject:cid]) title = [@"★ " stringByAppendingString:title];
    cell.textLabel.text = title;
    cell.textLabel.textColor = playing ? HostAccent() : HostText();
    cell.backgroundColor=playing?HostSelectedSurface():HostCard();
    cell.layer.cornerRadius=13; cell.layer.cornerCurve=kCACornerCurveContinuous; cell.clipsToBounds=YES;
    cell.layer.borderWidth=playing?.5:0; HostSetLayerBorderColor(cell,[HostAccent() colorWithAlphaComponent:.32]);
    if(playing){UIImageView *check=[[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"checkmark.circle.fill"]];check.tintColor=HostAccent();check.accessibilityLabel=@"正在播放";cell.accessoryView=check;cell.accessoryType=UITableViewCellAccessoryNone;}
    else {cell.accessoryView=nil;cell.accessoryType=UITableViewCellAccessoryDisclosureIndicator;}
    cell.accessibilityIdentifier=[@"channel-row-" stringByAppendingString:cid];
    cell.accessibilityLabel=[ch[@"name"] isKindOfClass:NSString.class]?ch[@"name"]:cid;
    cell.accessibilityValue=[self telemetryAccessibilityValueForChannel:ch selected:playing];
    cell.accessibilityHint=@"轻点播放，长按选择线路与节目单";
    NSString *logo = [ch[@"logo"] isKindOfClass:NSString.class] ? ch[@"logo"] : @"";
    BOOL showChannelLogo = [ProfileStore isChannelLogoEnabledForChannel:ch];
    cell.imageView.hidden = !showChannelLogo;
    if(!showChannelLogo)cell.imageView.accessibilityIdentifier=nil;
    cell.separatorInset = UIEdgeInsetsMake(0, showChannelLogo ? 80 : 16, 0, 0);
    if (!showChannelLogo) {cell.imageView.image=nil;cell.imageView.backgroundColor=UIColor.clearColor;cell.imageView.layer.cornerRadius=0;cell.imageView.clipsToBounds=NO;}
    else if (logo.length) {cell.imageView.image=nil;cell.imageView.backgroundColor=UIColor.clearColor;cell.imageView.layer.cornerRadius=0;cell.imageView.clipsToBounds=NO;[self loadLogo:logo into:cell.imageView];}
    else {cell.imageView.image=CCTVChannelLogoImage(ch);cell.imageView.accessibilityIdentifier=[@"channel-logo:" stringByAppendingString:cid];BOOL dark=CCTVChannelNeedsDarkLogoBacking(ch,cid);cell.imageView.backgroundColor=dark?[UIColor colorWithWhite:.10 alpha:1]:UIColor.clearColor;cell.imageView.layer.cornerRadius=dark?5:0;cell.imageView.clipsToBounds=dark;}
    cell.imageView.tintColor=HostAccent();
    NSDictionary *epg = self.epgCache[cid];
    NSString *nowTitle = [epg[@"now"] isKindOfClass:NSString.class] && [epg[@"now"] length] ? epg[@"now"] : nil;
    NSString *nextTitle = [epg[@"next"] isKindOfClass:NSString.class] && [epg[@"next"] length] ? epg[@"next"] : nil;
    NSUInteger sourceCount = [self sourceCountForChannel:ch];
    BOOL catchup = [ch[@"remoteURL"] length] && [self channelSupportsCatchup:ch];
    NSMutableArray<NSString *> *extraMeta = [NSMutableArray array];
    if (sourceCount > 1 && [ch[@"remoteURL"] length]) [extraMeta addObject:[NSString stringWithFormat:@"%lu 源", (unsigned long)sourceCount]];
    if (catchup) [extraMeta addObject:@"回看"];
    NSString *extraSuffix = extraMeta.count ? [@" · " stringByAppendingString:[extraMeta componentsJoinedByString:@" · "]] : @"";
    if (nowTitle) {
        NSString *epgLine = nextTitle ? [NSString stringWithFormat:@"正在播：%@ · 稍后：%@", nowTitle, nextTitle] : [NSString stringWithFormat:@"正在播：%@", nowTitle];
        cell.detailTextLabel.text = [epgLine stringByAppendingString:extraSuffix];
    } else if ([ch[@"remoteURL"] length]) {
        NSString *groupName=[ch[@"group"] isKindOfClass:NSString.class]&&[ch[@"group"] length]?ch[@"group"]:@"订阅源";
        NSString *baseSub = [groupName isEqualToString:@"订阅"] ? @"订阅源" : [NSString stringWithFormat:@"%@ · 订阅源", groupName];
        cell.detailTextLabel.text = [baseSub stringByAppendingString:extraSuffix];
    } else {
        NSUInteger routes = [ch[@"routes"] isKindOfClass:NSArray.class] ? [ch[@"routes"] count] : 0;
        NSString *groupName=[ch[@"group"] isKindOfClass:NSString.class]?ch[@"group"]:@"直播";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %lu 线路 · 时移回看", groupName, (unsigned long)routes];
    }
    if (self.recentsOnly) {
        for (NSDictionary *rec in self.recents) {
            if ([rec[@"id"] isEqualToString:cid] && [rec[@"watchedAt"] respondsToSelector:@selector(doubleValue)]) {
                NSTimeInterval elapsed = MAX(0, NSDate.date.timeIntervalSince1970 - [rec[@"watchedAt"] doubleValue]);
                NSString *timeTag = elapsed < 60 ? @"刚刚观看" : (elapsed < 3600 ? [NSString stringWithFormat:@"%.0f 分钟前观看", floor(elapsed / 60.0)] : (elapsed < 86400 ? [NSString stringWithFormat:@"%.0f 小时前观看", floor(elapsed / 3600.0)] : @"最近观看"));
                cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@", timeTag, cell.detailTextLabel.text ?: @""];
                break;
            }
        }
    }
    if([cell isKindOfClass:CCTVChannelListCell.class]){
        CCTVChannelListCell *listCell=(CCTVChannelListCell *)cell;
        BOOL showPreview=[ProfileStore isChannelPreviewEnabledForChannel:ch];
        UIImage *previewImg=showPreview?[self previewImageForChannel:ch]:nil;
        listCell.previewThumbView.hidden=(previewImg==nil);
        listCell.previewThumbView.image=previewImg;
        BOOL showTelemetry=[ProfileStore isChannelTelemetryEnabledForChannel:ch];
        listCell.telemetryBadgeLabel.hidden=!showTelemetry;
        if(showTelemetry){
            UIColor *tColor=nil;NSString *tText=[self telemetryBadgeTextForChannel:ch color:&tColor];
            listCell.telemetryBadgeLabel.text=[NSString stringWithFormat:@" %@ ",tText?:@""];
            listCell.telemetryBadgeLabel.textColor=tColor?:HostSecondaryText();
            listCell.telemetryBadgeLabel.backgroundColor=[HostRaisedSurface() colorWithAlphaComponent:0.88];
            cell.accessibilityValue=[self telemetryAccessibilityValueForChannel:ch selected:[cid isEqualToString:self.channelID]];
            if(tText.length&&![cell.detailTextLabel.text containsString:tText]){
                cell.detailTextLabel.text=[NSString stringWithFormat:@"%@ · %@",cell.detailTextLabel.text?:@"",tText];
            }
            if (!t.isDragging && !t.isDecelerating) [self probeTelemetryForChannel:ch];
        }else{
            listCell.telemetryBadgeLabel.text=nil;
        }
    }
    if (!self.epgCache[cid] && !t.isDragging && !t.isDecelerating) [self loadEPGForChannel:cid channel:ch section:ip];
    return cell;
}

- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [t deselectRowAtIndexPath:ip animated:YES];NSArray *rows=[self channelsForSection:ip.section tableView:t];if(ip.row>=rows.count)return;[self selectChannel:rows[ip.row]];
}
- (void)loadEPGForVisibleGridItems {
    if (!self.channelGrid || self.channelGrid.hidden) return;
    for (NSIndexPath *ip in self.channelGrid.indexPathsForVisibleItems) {
        if (ip.item < 0 || ip.item >= (NSInteger)self.shownChannels.count) continue;
        NSDictionary *ch = self.shownChannels[(NSUInteger)ip.item];
        NSString *cid = [ch[@"id"] isKindOfClass:NSString.class] ? ch[@"id"] : @"";
        if (cid.length && !self.epgCache[cid]) {
            [self loadEPGForChannel:cid channel:ch section:ip];
        }
        if ([ProfileStore isChannelTelemetryEnabledForChannel:ch]) {
            [self probeTelemetryForChannel:ch];
        }
    }
}
- (void)loadDeferredMetadataForVisibleTableRows {
    if (!self.table || self.table.hidden) return;
    for (NSIndexPath *ip in self.table.indexPathsForVisibleRows) {
        if (ip.row < 0 || ip.row >= (NSInteger)self.shownChannels.count) continue;
        NSDictionary *ch = self.shownChannels[(NSUInteger)ip.row];
        NSString *cid = [ch[@"id"] isKindOfClass:NSString.class] ? ch[@"id"] : @"";
        if (cid.length && !self.epgCache[cid]) [self loadEPGForChannel:cid channel:ch section:ip];
        if ([ProfileStore isChannelTelemetryEnabledForChannel:ch]) [self probeTelemetryForChannel:ch];
    }
}
- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    if (scrollView == self.channelGrid) [self loadEPGForVisibleGridItems];
    else if (scrollView == self.table) [self loadDeferredMetadataForVisibleTableRows];
}
- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if (!decelerate) {
        if (scrollView == self.channelGrid) [self loadEPGForVisibleGridItems];
        else if (scrollView == self.table) [self loadDeferredMetadataForVisibleTableRows];
    }
}
- (void)reloadVisibleCatalogItemForChannelID:(NSString *)cid {
    if (!cid.length || !self.isViewLoaded) return;
    NSIndexPath *matchPath = [self indexPathForChannelID:cid];
    if (!matchPath) return;
    NSInteger expectedCount = (NSInteger)self.shownChannels.count;
    [UIView performWithoutAnimation:^{
        if (self.table && !self.table.hidden && self.table.window &&
            [self.table numberOfSections] > 0 && [self.table numberOfRowsInSection:0] == expectedCount) {
            for (NSIndexPath *visibleRow in self.table.indexPathsForVisibleRows) {
                if (visibleRow.section == matchPath.section && visibleRow.row == matchPath.row) {
                    [self.table reloadRowsAtIndexPaths:@[visibleRow] withRowAnimation:UITableViewRowAnimationNone];
                    break;
                }
            }
        }
        if (self.channelGrid && !self.channelGrid.hidden && self.channelGrid.window &&
            [self.channelGrid numberOfSections] > 0 && [self.channelGrid numberOfItemsInSection:0] == expectedCount) {
            for (NSIndexPath *visibleItem in self.channelGrid.indexPathsForVisibleItems) {
                if (visibleItem.section == matchPath.section && visibleItem.item == matchPath.row) {
                    [self.channelGrid reloadItemsAtIndexPaths:@[visibleItem]];
                    break;
                }
            }
        }
    }];
}

- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    NSDictionary *ch = nil;
    NSIndexPath *ip = nil;
    UIView *source = g.view;
    if (g.view == self.table) {
        CGPoint point = [g locationInView:self.table];
        ip = [self.table indexPathForRowAtPoint:point];
        if (!ip) return;
        NSArray<NSDictionary *> *rows = [self channelsForSection:ip.section tableView:self.table];
        if (ip.row < 0 || ip.row >= (NSInteger)rows.count) return;
        ch = rows[(NSUInteger)ip.row];
        source = [self.table cellForRowAtIndexPath:ip] ?: self.table;
    } else if (g.view == self.channelGrid) {
        CGPoint point = [g locationInView:self.channelGrid];
        NSIndexPath *gridIP = [self.channelGrid indexPathForItemAtPoint:point];
        if (!gridIP || gridIP.item < 0 || gridIP.item >= (NSInteger)self.shownChannels.count) return;
        ch = self.shownChannels[(NSUInteger)gridIP.item];
        ip = [NSIndexPath indexPathForRow:gridIP.item inSection:0];
        source = [self.channelGrid cellForItemAtIndexPath:gridIP] ?: self.channelGrid;
    } else {
        return;
    }
    if ([ch[@"remoteURL"] length]) { [self presentSubscriptionActions:ch sourceView:source]; return; }
    [self presentRouteSheetForChannel:ch fromIndexPath:ip];
}

#pragma mark - 线路

- (void)showRoutes {
    if (!self.channelID.length) { [self log:@"请先选择频道"]; return; }
    NSDictionary *ch = [self channelWithID:self.channelID];
    if (!ch) return;
    [self presentRouteSheetForChannel:ch fromIndexPath:nil];
}

- (void)reloadActiveCatalogView {
    if (!self.isViewLoaded) return;
    if (self.gridMode) [self.channelGrid reloadData];
    else [self.table reloadData];
}
- (void)ensureChannelLookupIndexes {
    NSArray<NSDictionary *> *currentAll = self.allChannels;
    if (self.channelIndexSourceArray == currentAll && self.channelIndexByID) return;
    NSMutableDictionary<NSString *, NSDictionary *> *idMap = [NSMutableDictionary dictionaryWithCapacity:currentAll.count];
    NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *groupMap = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *catchupGroup = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *catchupCanon = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *nativeNames = [NSMutableDictionary dictionary];
    for (NSDictionary *c in currentAll) {
        if (![c isKindOfClass:NSDictionary.class]) continue;
        NSString *k = [c[@"id"] isKindOfClass:NSString.class] ? c[@"id"] : @"";
        if (k.length && !idMap[k]) idMap[k] = c;
        BOOL isRemote = [c[@"remoteURL"] length] > 0;
        if(isRemote){NSString *group=CCTVRouteGroupKey(c);if(group.length){if(!groupMap[group])groupMap[group]=[NSMutableArray array];[groupMap[group] addObject:c];}}
        if (!isRemote) {
            NSString *nm = [c[@"name"] isKindOfClass:NSString.class] ? c[@"name"] : @"";
            if (nm.length && k.length && !nativeNames[nm]) nativeNames[nm] = k;
        } else if ([c[@"catchupSource"] isKindOfClass:NSString.class] && [c[@"catchupSource"] length] > 0) {
            NSString *gk = CCTVRouteGroupKey(c);
            if (gk.length) { if(!catchupGroup[gk])catchupGroup[gk]=[NSMutableArray array]; [catchupGroup[gk] addObject:c]; }
            NSString *cn = [ProfileStore canonicalStationIDForChannel:c];
            if (cn.length) { if(!catchupCanon[cn])catchupCanon[cn]=[NSMutableArray array]; [catchupCanon[cn] addObject:c]; }
        }
    }
    self.channelIndexByID = idMap.copy;
    self.channelIndexByGroupKey = groupMap.copy;
    self.catchupIndexByGroupKey = catchupGroup.copy;
    self.catchupIndexByCanonical = catchupCanon.copy;
    self.nativeIDIndexByName = nativeNames.copy;
    self.channelIndexSourceArray = currentAll;
}
- (NSDictionary *)channelWithID:(NSString *)cid {
    if (!cid.length) return nil;
    [self ensureChannelLookupIndexes];
    return self.channelIndexByID[cid];
}
- (void)switchToAdjacentChannel:(NSInteger)delta {
    NSArray<NSDictionary *> *list = self.shownChannels.count ? self.shownChannels : self.allChannels;
    if (!list.count) return;
    NSInteger currentIdx = NSNotFound;
    if (self.channelID.length) {
        currentIdx = (NSInteger)[list indexOfObjectPassingTest:^BOOL(NSDictionary *c, NSUInteger idx, BOOL *stop) {
            return [c[@"id"] isEqualToString:self.channelID];
        }];
    }
    NSInteger count = (NSInteger)list.count;
    NSInteger nextIdx = (currentIdx == NSNotFound) ? (delta >= 0 ? 0 : count - 1) : ((currentIdx + delta) % count + count) % count;
    NSDictionary *target = list[(NSUInteger)nextIdx];
    if (target) {
        [self selectChannel:target];
        [self scrollCatalogToPlayingChannel];
    }
}

- (void)showNativeQualityPicker {
    if (!self.nativeRateController) self.nativeRateController = [CCTVNativeRateController new];
    NSString *cid = self.channelID ?: @"";
    NSArray<NSDictionary *> *options = [self.nativeRateController availableTierOptionsForChannelID:cid];
    NSString *currentBadge = [self.nativeRateController currentControlSheetBadgeText];
    __weak typeof(self) weakSelf = self;
    NSMutableArray<HostGlassSheetAction *> *rows = [NSMutableArray array];
    for (NSDictionary *opt in options) {
        NSString *tid = opt[@"id"];
        BOOL selected = [opt[@"selected"] boolValue];
        [rows addObject:[HostGlassSheetAction actionWithTitle:opt[@"title"]
                                                     subtitle:opt[@"subtitle"]
                                                        value:opt[@"value"]
                                                         icon:opt[@"icon"]
                                                         tint:HostAccent()
                                                  destructive:NO
                                                     selected:selected
                                                      handler:^{
            RootViewController *owner = weakSelf;
            if (!owner) return;
            [owner.nativePreloader cancel];
            if (!owner.currentPlayer || owner.avPlayer || owner.remoteAdapter) {
                [CCTVNativeRateController setPreferredTierID:tid];
                [owner log:@"央视直播默认画质档位已设为 %@", [CCTVNativeRateController displayTitleForTierID:tid]];
                return;
            }
            [owner.nativeRateController switchPlayer:owner.currentPlayer
                                           channelID:owner.channelID
                                            toTierID:tid
                                    reconfigFallback:^{ [owner playSelectedNativeRouteOrChannel]; }
                                          completion:^(BOOL ok, NSString *summary, NSError *err) {
                [owner log:@"画质档位切换：%@%@", summary ?: @"", err ? [NSString stringWithFormat:@" (%ld)", (long)err.code] : @""];
                if (ok) {
                    owner.liveVideoSize = CGSizeZero;
                    owner.liveBitrateBps = 0;
                    owner.livePeakBitrateBps = 0;
                    [owner updateLiveQualityBadge];
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        [weakSelf updateLiveQualityBadge];
                    });
                    if (owner.playerTabs.selectedSegmentIndex == 3) [owner selectPlayerPanel];
                }
            }];
        }]];
    }
    NSString *sub = self.nativeRateController.observedVideoTracks.count
        ? [NSString stringWithFormat:@"当前频道实测 %lu 档视频轨 · 默认 1080P，无更高档时取最高可用，弱网逐级下调", (unsigned long)self.nativeRateController.observedVideoTracks.count]
        : @"默认 1080P（b=200-4000），源站不足 1080P 时自动取最高可用轨，弱网时逐级平滑下调";
    [HostGlassActionSheetViewController presentOn:self
                                            title:(self.channelName.length ? [NSString stringWithFormat:@"%@ · 画质档位", self.channelName] : @"画质档位")
                                         subtitle:sub
                                        badgeText:[NSString stringWithFormat:@"画质 · %@", currentBadge]
                                       badgeColor:HostAccent()
                                         sections:@[[HostGlassSheetSection sectionWithTitle:@"央视 SDK 码率档位" actions:rows]]
                                       sourceView:(self.moreBtn ?: self.view)];
}

- (void)presentRouteSheetForChannel:(NSDictionary *)ch fromIndexPath:(NSIndexPath *)ip {
    if([ch[@"remoteURL"] length]){[self showRemoteTools:ch];return;}
    NSArray *routes = [ch[@"routes"] isKindOfClass:NSArray.class] ? ch[@"routes"] : @[];
    BOOL isActiveChannel = [ch[@"id"] isEqual:self.channelID];
    BOOL autoSelected = isActiveChannel && (self.requestedNativeRoute == nil);
    __weak typeof(self) weakSelf = self;
    NSMutableArray<HostGlassSheetAction *> *routeRows = [NSMutableArray array];
    [routeRows addObject:[HostGlassSheetAction actionWithTitle:@"SDK 自动选线（推荐）" subtitle:@"智能调度最优清晰度与节点" value:@"自动" icon:@"sparkles" tint:HostAccent() destructive:NO selected:autoSelected handler:^{[weakSelf playChannel:ch route:nil];}]];
    for (NSDictionary *r in routes) {
        NSString *res = [r[@"w"] intValue] > 0 ? [NSString stringWithFormat:@"%dx%d", [r[@"w"] intValue], [r[@"h"] intValue]] : @"";
        BOOL routeSelected = isActiveChannel && self.requestedNativeRoute && [[r[@"provider"] description] caseInsensitiveCompare:[self.requestedNativeRoute[@"provider"] description] ?: @""] == NSOrderedSame;
        NSString *modeTag = CCTVRouteRequiresSDK(r) ? @"UDRM" : @"HLS";
        NSString *title = [NSString stringWithFormat:@"自选地址 %@ · %@", [r[@"provider"] uppercaseString], modeTag];
        [routeRows addObject:[HostGlassSheetAction actionWithTitle:title subtitle:(res.length ? [NSString stringWithFormat:@"源标注分辨率 %@", res] : @"自选播放地址") value:modeTag icon:@"antenna.radiowaves.left.and.right" tint:(routeSelected ? HostAccent() : UIColor.systemBlueColor) destructive:NO selected:routeSelected handler:^{[weakSelf playChannel:ch route:r];}]];
    }
    NSMutableArray<HostGlassSheetAction *> *extraRows = [NSMutableArray array];
    NSString *qualityTag = self.nativeRateController ? [self.nativeRateController currentControlSheetBadgeText] : [CCTVNativeRateController shortBadgeForTierID:[CCTVNativeRateController preferredTierID]];
    [extraRows addObject:[HostGlassSheetAction actionWithTitle:@"画质档位" subtitle:@"选择多档位码率（默认最高画质）" value:qualityTag icon:@"4k.tv" tint:HostAccent() destructive:NO selected:NO handler:^{[weakSelf showNativeQualityPicker];}]];
    [extraRows addObject:[HostGlassSheetAction actionWithTitle:@"节目单与回看" subtitle:@"浏览频道今日预告与 7 天回看" value:nil icon:@"calendar.badge.clock" tint:UIColor.systemBlueColor destructive:NO selected:NO handler:^{[weakSelf openEPGforChannel:ch[@"id"] name:ch[@"name"]];}]];
    if ([ch[@"id"] isEqual:self.channelID] && self.currentPlayer && !self.avPlayer) {
        [extraRows addObject:[HostGlassSheetAction actionWithTitle:@"时移 / 回看" subtitle:@"快速回退 5/15/30/60 分钟" value:nil icon:@"clock.arrow.circlepath" tint:UIColor.systemOrangeColor destructive:NO selected:NO handler:^{[weakSelf showNativeTimeshiftActions];}]];
        if (self.nativeTimeShiftActive) {
            [extraRows addObject:[HostGlassSheetAction actionWithTitle:@"返回直播" subtitle:@"结束时移并回到最新直播流" value:nil icon:@"dot.radiowaves.left.and.right" tint:UIColor.systemGreenColor destructive:NO selected:NO handler:^{[weakSelf returnToLivePlayback];}]];
        }
    }
    NSString *currentRoute = isActiveChannel ? (self.routeName ?: @"自动") : @"未选择";
    UITableViewCell *anchorCell = (ip && self.table && !self.table.hidden) ? [self.table cellForRowAtIndexPath:ip] : nil;
    [HostGlassActionSheetViewController presentOn:self
                                            title:(ch[@"name"] ?: @"切换线路")
                                         subtitle:[NSString stringWithFormat:@"当前线路：%@ · %lu 个地址 · 自选地址交给央视 SDK 播放", currentRoute, (unsigned long)routes.count]
                                        badgeText:[NSString stringWithFormat:@"线路 · %@", currentRoute]
                                       badgeColor:HostAccent()
                                         sections:@[
                                             [HostGlassSheetSection sectionWithTitle:@"信号线路" actions:routeRows],
                                             [HostGlassSheetSection sectionWithTitle:@"画质、节目单与时移" actions:extraRows]
                                         ]
                                       sourceView:(anchorCell ?: self.view)];
}
- (NSArray<NSDictionary *> *)playerCategoryRows {
    NSArray *groups=[self currentCatalogGroupTitles];
    NSSet *disabled=[NSSet setWithArray:[NSUserDefaults.standardUserDefaults arrayForKey:@"disabledSubscriptions"]?:@[]];
    NSSet *favoriteIDs=[NSSet setWithArray:self.favorites?:@[]];
    NSSet *recentIDs=[NSSet setWithArray:[self.recents valueForKey:@"id"]?:@[]];
    NSMutableDictionary<NSString *,NSNumber *> *counts=[NSMutableDictionary dictionary];
    for(NSDictionary *channel in self.allChannels){
        BOOL remote=[channel[@"remoteURL"] length]>0;
        if(!remote&&(!CCTVBoolPreference(@"nativeChannelsEnabled",YES)||self.activeSource.length))continue;
        if(remote){NSMutableSet *owners=[NSMutableSet setWithArray:CCTVStringArrayValue(channel[@"subscriptionSources"])];[owners minusSet:disabled];if(!owners.count||(self.activeSource.length&&![owners containsObject:self.activeSource]))continue;}
        NSString *cid=[channel[@"id"] isKindOfClass:NSString.class]?channel[@"id"]:@"";
        if([favoriteIDs containsObject:cid])counts[@"收藏"]=@([counts[@"收藏"] unsignedIntegerValue]+1);
        if([recentIDs containsObject:cid])counts[@"最近"]=@([counts[@"最近"] unsignedIntegerValue]+1);
        if(remote!=self.subscriptionCatalog)continue;
        NSString *query=self.query.lowercaseString;NSString *name=[channel[@"name"] isKindOfClass:NSString.class]?channel[@"name"]:@"";
        if(query.length){
            NSString *groupStr=[channel[@"group"] isKindOfClass:NSString.class]?channel[@"group"]:@"";
            NSString *epgNow=[self.epgCache[cid][@"now"] isKindOfClass:NSString.class]?self.epgCache[cid][@"now"]:@"";
            NSString *canonical=[ProfileStore canonicalStationIDForChannel:channel]?:@"";
            BOOL matched=[name.lowercaseString containsString:query] || [cid.lowercaseString containsString:query] || [groupStr.lowercaseString containsString:query] || [epgNow.lowercaseString containsString:query] || [canonical.lowercaseString containsString:query];
            if(!matched)continue;
        }
        counts[@"全部"]=@([counts[@"全部"] unsignedIntegerValue]+1);
        NSString *group=[channel[@"group"] isKindOfClass:NSString.class]?channel[@"group"]:@"其他";
        if([group isEqualToString:@"熊猫"])group=@"央视";
        if(self.subscriptionCatalog&&![@[@"央视",@"卫视",@"地方"] containsObject:group])group=@"其他";
        counts[group]=@([counts[group] unsignedIntegerValue]+1);
    }
    NSDictionary<NSString *,NSString *> *groupIcons=@{@"全部":@"square.grid.2x2",@"央视":@"tv.fill",@"卫视":@"sparkles.tv",@"地方":@"map.fill",@"教育":@"book.fill",@"其他":@"rectangle.stack.fill",@"收藏":@"heart.fill",@"最近":@"clock.arrow.circlepath"};
    NSMutableArray *rows=[NSMutableArray array];for(NSUInteger i=0;i<groups.count;i++){NSString *group=groups[i];NSUInteger c=(unsigned long)[counts[group] unsignedIntegerValue];BOOL sel=(self.groupControl.selectedSegmentIndex==(NSInteger)i);[rows addObject:@{@"index":@(i),@"title":group,@"detail":[NSString stringWithFormat:@"%lu 个频道",(unsigned long)c],@"badge":sel?[NSString stringWithFormat:@"✓ %lu",(unsigned long)c]:[NSString stringWithFormat:@"%lu 频道",(unsigned long)c],@"selected":@(sel),@"symbol":groupIcons[group]?:@"folder"}];}return rows;
}
- (CCTVPlaybackListPanelController *)categoryPanel {
    CCTVPlaybackListPanelController *panel=[CCTVPlaybackListPanelController new];panel.items=[self playerCategoryRows];panel.emptyMessage=@"当前没有可显示的频道分组";__weak typeof(self) weakSelf=self;
    panel.selectionHandler=^(NSDictionary *item){RootViewController *owner=weakSelf;if(!owner)return;owner.groupControl.selectedSegmentIndex=[item[@"index"] integerValue];[owner onGroupChanged];owner.playerTabs.selectedSegmentIndex=1;[owner selectPlayerPanel];};return panel;
}
- (NSDictionary *)alternateChannelForURL:(NSString *)url matching:(NSDictionary *)channel {
    NSString *group=CCTVRouteGroupKey(channel);
    NSSet *disabled=[NSSet setWithArray:[NSUserDefaults.standardUserDefaults arrayForKey:@"disabledSubscriptions"]?:@[]];
    for(NSDictionary *candidate in self.allChannels){
        if(![[self stableURLKey:candidate[@"remoteURL"]] isEqual:[self stableURLKey:url]]||![CCTVRouteGroupKey(candidate) isEqual:group])continue;
        for(NSString *source in CCTVStringArrayValue(candidate[@"subscriptionSources"])){
            if([self.subscriptionURLs containsObject:source]&&![disabled containsObject:source])return candidate;
        }
    }
    return nil;
}
- (CCTVPlaybackListPanelController *)routesPanel {
    CCTVPlaybackListPanelController *panel=[CCTVPlaybackListPanelController new];NSMutableArray *rows=[NSMutableArray array];NSDictionary *channel=[self channelWithID:self.channelID];
    if(self.currentRemoteURL.length&&!self.nativePlainRouteActive){
        NSString *name=channel[@"name"]?:self.channelName?:@"订阅频道";NSArray *alternates=self.altSources[CCTVRouteGroupKey(channel)]?:@[self.currentRemoteURL];NSMutableSet *seen=[NSMutableSet set];NSUInteger index=0;
        for(NSString *url in alternates){NSString *stable=[self stableURLKey:url];if(!stable.length||[seen containsObject:stable])continue;[seen addObject:stable];index++;BOOL selected=[stable isEqualToString:self.currentRemoteURL];NSURL *target=[NSURL URLWithString:url];NSString *host=target.host?:@"播放源";NSString *title=alternates.count>1?[NSString stringWithFormat:@"播放源 %lu · %@",(unsigned long)index,host]:name;NSString *detail=[NSString stringWithFormat:@"%@\n%@",selected?@"当前播放中":@"点按切换至此源",[self displaySafeSourceURL:url]];[rows addObject:@{@"kind":@"remote",@"url":url,@"title":title,@"detail":detail,@"badge":selected?@"● 当前":@"切换",@"selected":@(selected),@"symbol":@"dot.radiowaves.left.and.right"}];}
    }else if(channel){
        NSArray *routes=[channel[@"routes"] isKindOfClass:NSArray.class]?channel[@"routes"]:@[];BOOL automatic=self.requestedNativeRoute==nil;
        NSString *qualitySummary=self.nativeRateController?[self.nativeRateController playbackInfoSummaryText]:[CCTVNativeRateController displayTitleForTierID:[CCTVNativeRateController preferredTierID]];
        NSString *qualityBadge=self.nativeRateController?[self.nativeRateController currentControlSheetBadgeText]:[CCTVNativeRateController shortBadgeForTierID:[CCTVNativeRateController preferredTierID]];
        [rows addObject:@{@"kind":@"quality",@"title":@"画质档位（多档高码率）",@"detail":[NSString stringWithFormat:@"当前：%@ · 点按切换 4K / 1080P50 / 1080P / 720P / 540P / 360P / 自动",qualitySummary],@"badge":qualityBadge,@"selected":@NO,@"symbol":@"4k.tv"}];
        [rows addObject:@{@"kind":@"automatic",@"title":@"SDK 自动选择",@"detail":@"由央视 SDK 调度并处理版权；节点未主动探测",@"badge":automatic?@"● 当前":@"推荐",@"selected":@(automatic),@"symbol":@"sparkles"}];
        for(NSDictionary *route in routes){NSString *provider=[route[@"provider"] isKindOfClass:NSString.class]?route[@"provider"]:@"线路";NSInteger width=[route[@"w"] integerValue],height=[route[@"h"] integerValue];NSString *resolution=width>0&&height>0?[NSString stringWithFormat:@"源标注 %ld × %ld",(long)width,(long)height]:@"源标注分辨率未知";NSString *url=[route[@"url"] isKindOfClass:NSString.class]?route[@"url"]:@"";BOOL selected=[provider caseInsensitiveCompare:self.requestedNativeRoute[@"provider"]?:@""]==NSOrderedSame;NSString *badge=selected?@"● 当前":(CCTVRouteRequiresSDK(route)?@"UDRM":@"HLS");[rows addObject:@{@"kind":@"native",@"route":route,@"title":[NSString stringWithFormat:@"自选地址 %@",provider.uppercaseString],@"detail":[NSString stringWithFormat:@"%@ · 明文用 AVPlayer，其余交给央视 SDK\n%@",resolution,[self displaySafeSourceURL:url]],@"badge":badge,@"selected":@(selected),@"symbol":@"antenna.radiowaves.left.and.right"}];}
    }
    panel.items=rows;panel.emptyMessage=self.channelID.length?@"此频道没有可用的线路信息。可以使用顶部线路菜单或检查频道来源。":@"请先选择频道";__weak typeof(self) weakSelf=self;
    NSString *panelChannelID=self.channelID.copy;
    panel.selectionHandler=^(NSDictionary *item){RootViewController *owner=weakSelf;if(!owner||![owner.channelID isEqual:panelChannelID])return;if([item[@"kind"] isEqual:@"quality"]){[owner showNativeQualityPicker];return;}NSDictionary *active=[owner channelWithID:owner.channelID];if([item[@"kind"] isEqual:@"remote"]){NSDictionary *next=[owner alternateChannelForURL:item[@"url"] matching:active];if(next)[owner routePlayback:next];[owner configureCatalogNavigation];return;}if(!active)return;[owner playChannel:active route:[item[@"kind"] isEqual:@"native"]?item[@"route"]:nil];[owner configureCatalogNavigation];};return panel;
}
- (void)selectPlayerPanel {
    if(self.playbackPanel){[self.playbackPanel willMoveToParentViewController:nil];[self.playbackPanel.view removeFromSuperview];[self.playbackPanel removeFromParentViewController];self.playbackPanel=nil;}
    NSInteger index=self.playerTabs.selectedSegmentIndex;UIViewController *v=nil;
    if(index==0)v=[self categoryPanel];else if(index==2)v=[self epgPageForChannel:self.channelID name:self.channelName];else if(index==3)v=[self routesPanel];
    if(v){self.playbackPanel=v;[self addChildViewController:v];[self.view addSubview:v.view];[v didMoveToParentViewController:self];}[self.view setNeedsLayout];
}

- (void)presentSubscriptionActions:(NSDictionary *)channel sourceView:(UIView *)source {
    __weak typeof(self) weakSelf=self;
    NSArray<HostGlassSheetAction *> *acts=@[
        [HostGlassSheetAction actionWithTitle:@"节目单与回看" subtitle:@"浏览频道预告并支持回看" value:nil icon:@"calendar.badge.clock" tint:UIColor.systemBlueColor destructive:NO selected:NO handler:^{[weakSelf openEPGforChannel:channel[@"id"] name:channel[@"name"]];}]
    ];
    NSArray<HostGlassSheetAction *> *danger=@[
        [HostGlassSheetAction actionWithTitle:@"从列表移除" subtitle:@"从当前频道列表及缓存中删除此条目" value:nil icon:@"trash" tint:UIColor.systemRedColor destructive:YES selected:NO handler:^{
            RootViewController *owner=weakSelf;if(!owner)return;
            NSMutableArray *m=[owner.allChannels mutableCopy];
            [m removeObject:channel];
            owner.allChannels=m;
            CCTVBumpCatalogVersion(owner);
            NSString *groupKey=CCTVRouteGroupKey(channel);
            NSString *remURL=[channel[@"remoteURL"] isKindOfClass:NSString.class]?channel[@"remoteURL"]:@"";
            if(groupKey.length&&remURL.length&&owner.altSources[groupKey]){
                NSMutableArray *alts=[owner.altSources[groupKey] mutableCopy];
                [alts removeObject:remURL];
                if(alts.count)owner.altSources[groupKey]=alts;
                else[owner.altSources removeObjectForKey:groupKey];
            }
            NSString *cid=[channel[@"id"] isKindOfClass:NSString.class]?channel[@"id"]:@"";
            for(NSString *subSource in CCTVStringArrayValue(channel[@"subscriptionSources"])){
                NSDictionary *meta=[ProfileStore metadata:subSource];
                NSArray *cached=[meta[@"cachedChannels"] isKindOfClass:NSArray.class]?meta[@"cachedChannels"]:nil;
                if(!cached.count)continue;
                NSMutableArray *updated=[NSMutableArray arrayWithCapacity:cached.count];
                for(NSDictionary *row in cached){
                    if(![row isKindOfClass:NSDictionary.class])continue;
                    if((cid.length&&[row[@"id"] isEqual:cid])||(remURL.length&&[row[@"remoteURL"] isEqual:remURL]))continue;
                    [updated addObject:row];
                }
                if(updated.count!=cached.count)[ProfileStore update:subSource values:@{@"cachedChannels":updated,@"count":@(updated.count)}];
            }
            [owner applyFilter];
        }]
    ];
    [HostGlassActionSheetViewController presentOn:self
                                            title:(channel[@"name"]?:@"订阅频道")
                                         subtitle:channel[@"remoteURL"]
                                        badgeText:@"订阅频道"
                                       badgeColor:HostAccent()
                                         sections:@[
                                             [HostGlassSheetSection sectionWithTitle:@"频道功能" actions:acts],
                                             [HostGlassSheetSection sectionWithTitle:@"管理" actions:danger]
                                         ]
                                       sourceView:(source?:self.view)];
}

- (NSIndexPath *)indexPathForChannelID:(NSString *)cid {
    if (!cid.length) return nil;
    NSArray<NSDictionary *> *currentShown = self.shownChannels;
    if (self.shownChannelIndexSourceArray != currentShown || !self.shownChannelIndexByID) {
        NSMutableDictionary<NSString *, NSNumber *> *map = [NSMutableDictionary dictionaryWithCapacity:currentShown.count];
        for (NSUInteger i = 0; i < currentShown.count; i++) {
            NSString *k = [currentShown[i][@"id"] isKindOfClass:NSString.class] ? currentShown[i][@"id"] : @"";
            if (k.length && !map[k]) map[k] = @(i);
        }
        self.shownChannelIndexByID = map.copy;
        self.shownChannelIndexSourceArray = currentShown;
    }
    NSNumber *idx = self.shownChannelIndexByID[cid];
    return idx ? [NSIndexPath indexPathForRow:idx.integerValue inSection:0] : nil;
}

#pragma mark - 台标

- (void)loadLogo:(NSString *)url into:(UIImageView *)iv {
    [[HostImageLoader shared] loadURL:url intoImageView:iv];
}

#pragma mark - 搜索 / 最近 / 节目单缓存

- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
    if(self.activeTab>=2)return;
    if(sc.searchBar.searchTextField.markedTextRange)return;
    self.query = [sc.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSUInteger generation=++self.catalogSearchGeneration;
    if(!self.query.length){[self applyFilter];return;}
    __weak typeof(self) weakSelf=self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,120*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        if(generation==weakSelf.catalogSearchGeneration && weakSelf.activeTab<2)[weakSelf applyFilter];
    });
}

- (void)enableNativeChannelsFromEmptyState {
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"nativeChannelsEnabled"];
    self.activeSource = nil;
    self.favoritesOnly = NO;
    self.recentsOnly = NO;
    self.catchupOnlyFilter = NO;
    self.groupControl.selectedSegmentIndex = 0;
    [self configureCatalogNavigation];
    [self applyFilter];
    [self updateLiveResourceCapsule];
}

- (void)resetCatalogFilterToAll {
    self.favoritesOnly = NO;
    self.recentsOnly = NO;
    self.catchupOnlyFilter = NO;
    self.query = @"";
    self.searchController.searchBar.text = @"";
    self.groupControl.selectedSegmentIndex = 0;
    [self configureCatalogNavigation];
    [self applyFilter];
}

- (UIView *)buildCatalogEmptyBackgroundViewWithMessage:(NSString *)message {
    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 260)];
    container.backgroundColor = UIColor.clearColor;
    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:container.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:container.centerYAnchor constant:-12],
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:container.leadingAnchor constant:28],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:container.trailingAnchor constant:-28]
    ]];
    NSString *symbolName = self.query.length ? @"magnifyingglass" : (self.recentsOnly ? @"clock.arrow.circlepath" : (self.favoritesOnly ? @"heart.slash" : (self.subscriptionCatalog ? @"dot.radiowaves.left.and.right" : @"tv.slash")));
    UIImageView *iconView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbolName withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:30 weight:UIImageSymbolWeightMedium]]];
    iconView.tintColor = HostMutedText();
    [stack addArrangedSubview:iconView];
    UILabel *hint = [UILabel new];
    hint.text = message;
    hint.numberOfLines = 0;
    hint.textAlignment = NSTextAlignmentCenter;
    hint.textColor = HostSecondaryText();
    hint.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    hint.adjustsFontForContentSizeCategory = YES;
    [stack addArrangedSubview:hint];
    UIButton *actionButton = nil;
    if (!self.subscriptionCatalog && !CCTVBoolPreference(@"nativeChannelsEnabled", YES)) {
        actionButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [actionButton setTitle:@"  立即启用官方频道  " forState:UIControlStateNormal];
        HostStylePillButton(actionButton, YES);
        actionButton.accessibilityIdentifier = @"catalog.empty.enable-native";
        [actionButton addTarget:self action:@selector(enableNativeChannelsFromEmptyState) forControlEvents:UIControlEventTouchUpInside];
    } else if (self.favoritesOnly || self.recentsOnly || self.catchupOnlyFilter || self.query.length || self.groupControl.selectedSegmentIndex > 0) {
        actionButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [actionButton setTitle:@"  查看全部频道  " forState:UIControlStateNormal];
        HostStylePillButton(actionButton, NO);
        actionButton.accessibilityIdentifier = @"catalog.empty.reset-filter";
        [actionButton addTarget:self action:@selector(resetCatalogFilterToAll) forControlEvents:UIControlEventTouchUpInside];
    } else if (self.subscriptionCatalog) {
        actionButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [actionButton setTitle:@"  添加直播订阅  " forState:UIControlStateNormal];
        HostStylePillButton(actionButton, YES);
        actionButton.accessibilityIdentifier = @"catalog.empty.add-subscription";
        [actionButton addTarget:self action:@selector(addSubscription) forControlEvents:UIControlEventTouchUpInside];
    }
    if (actionButton) {
        [actionButton.heightAnchor constraintGreaterThanOrEqualToConstant:38].active = YES;
        [stack addArrangedSubview:actionButton];
    }
    return container;
}

- (void)applyFilter {
    BOOL incremental=[objc_getAssociatedObject(self,&CCTVCatalogIncrementalRefreshKey) boolValue];
    objc_setAssociatedObject(self,&CCTVCatalogIncrementalRefreshKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSArray<NSDictionary *> *oldShown=incremental?[self.shownChannels copy]:nil;
    NSSet *disabled=[NSSet setWithArray:[NSUserDefaults.standardUserDefaults arrayForKey:@"disabledSubscriptions"]?:@[]];
    NSArray *groups = [[self currentCatalogGroupTitles] copy];
    NSInteger idx = self.groupControl.selectedSegmentIndex;
    NSString *selectedGroup = (idx >= 0 && idx < (NSInteger)groups.count) ? groups[idx] : @"全部";
    BOOL isRecentsSegment = self.recentsOnly || [selectedGroup isEqualToString:@"最近"];
    BOOL isFavoritesSegment = !isRecentsSegment && (self.favoritesOnly || [selectedGroup isEqualToString:@"收藏"]);
    BOOL favoritesOnly = self.favoritesOnly;
    BOOL subscriptionCatalog = self.subscriptionCatalog;
    BOOL nativeEnabled = CCTVBoolPreference(@"nativeChannelsEnabled", YES);
    NSString *activeSource = [self.activeSource copy];
    NSArray *allChannelsSnapshot = [self.allChannels copy] ?: @[];
    NSArray *favoritesSnapshot = [self.favorites copy] ?: @[];
    NSArray *recentsSnapshot = [self.recents copy] ?: @[];
    NSString *querySnapshot = [self.query copy] ?: @"";
    NSDictionary *epgSnapshot = [self.epgCache copy] ?: @{};
    BOOL catchupOnly = self.catchupOnlyFilter;
    BOOL hideDead = [self isHideUnreachableChannelsEnabled];
    NSString *dynamicGroupSnapshot = [[self selectedDynamicGroupTitle] copy] ?: @"";
    NSArray<NSString *> *pinnedSnapshot = [[HostLibraryStore.shared pinnedChannels] copy] ?: @[];
    NSInteger sortMode = self.channelSortMode;
    NSDictionary *telemetrySnapshot = [self.channelTelemetryStore copy] ?: @{};
    NSTimeInterval sampleNow=NSDate.date.timeIntervalSince1970;
    NSUInteger catalogVersion = CCTVCurrentCatalogVersion(self);
    [self ensureChannelLookupIndexes];
    NSDictionary<NSString *, NSArray<NSDictionary *> *> *catchupGroupSnapshot = [self.catchupIndexByGroupKey copy] ?: @{};
    NSDictionary<NSString *, NSArray<NSDictionary *> *> *catchupCanonicalSnapshot = [self.catchupIndexByCanonical copy] ?: @{};

    NSMutableSet<NSString *> *matchingOwnersSnapshot = nil;
    if (activeSource.length) {
        matchingOwnersSnapshot = [NSMutableSet set];
        for (NSDictionary *c in allChannelsSnapshot) {
            for (NSString *subOwner in CCTVStringArrayValue(c[@"subscriptionSources"])) {
                if (![disabled containsObject:subOwner] && ![matchingOwnersSnapshot containsObject:subOwner] && [self subscriptionOwner:subOwner matchesLiveResourceSource:activeSource]) {
                    [matchingOwnersSnapshot addObject:subOwner];
                }
            }
        }
    }
    NSSet<NSString *> *matchingOwners = [matchingOwnersSnapshot copy];

    NSUInteger generation = [objc_getAssociatedObject(self, &CCTVCatalogFilterGenerationKey) unsignedIntegerValue] + 1;
    objc_setAssociatedObject(self, &CCTVCatalogFilterGenerationKey, @(generation), OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    NSArray *(^computeFiltered)(RootViewController *owner) = ^NSArray *(RootViewController *owner) {
        (void)owner;
        NSArray *base=[allChannelsSnapshot filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *c,NSDictionary *bindings){
            BOOL remote=[c[@"remoteURL"] length]>0;
            if(!favoritesOnly && !isFavoritesSegment && !isRecentsSegment && remote!=subscriptionCatalog)return NO;
            if(!remote)return nativeEnabled && (!activeSource || !activeSource.length);
            NSSet *owners=[NSSet setWithArray:CCTVStringArrayValue(c[@"subscriptionSources"])];NSMutableSet *enabled=[owners mutableCopy];[enabled minusSet:disabled];
            if(!enabled.count)return NO;
            if(!activeSource.length)return YES;
            for(NSString *subOwner in enabled)if([matchingOwners containsObject:subOwner])return YES;
            return NO;
        }]];
        if (favoritesOnly) {
            NSSet *ids=[NSSet setWithArray:favoritesSnapshot];
            base=[base filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *o, NSDictionary *b){ return [ids containsObject:o[@"id"] ?: @""]; }]];
        } else if (isRecentsSegment) {
            NSMutableDictionary<NSString *, NSDictionary *> *byID = [NSMutableDictionary dictionary];
            for (NSDictionary *ch in base) {
                NSString *cid = [ch[@"id"] isKindOfClass:NSString.class] ? ch[@"id"] : @"";
                if (cid.length && !byID[cid]) byID[cid] = ch;
            }
            NSMutableArray<NSDictionary *> *orderedRecents = [NSMutableArray array];
            for (NSDictionary *r in recentsSnapshot) {
                NSString *rid = [r[@"id"] isKindOfClass:NSString.class] ? r[@"id"] : @"";
                NSDictionary *matched = rid.length ? byID[rid] : nil;
                if (matched) [orderedRecents addObject:matched];
            }
            base = orderedRecents;
        } else if (dynamicGroupSnapshot.length) {
            base = [base filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *o, NSDictionary *b) {
                return [o[@"group"] isKindOfClass:NSString.class] && [o[@"group"] isEqualToString:dynamicGroupSnapshot];
            }]];
        } else if (idx > 0 && idx < (NSInteger)groups.count) {
            NSString *g = groups[idx];
            base = [base filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *o, NSDictionary *b) {
                BOOL exact = [o[@"group"] isKindOfClass:NSString.class] && [o[@"group"] isEqualToString:g];
                if (exact) return YES;
                if ([g isEqualToString:@"央视"] && [o[@"group"] isKindOfClass:NSString.class] && [o[@"group"] isEqualToString:@"熊猫"]) return YES;
                if ([g isEqualToString:@"其他"] && [o[@"group"] isKindOfClass:NSString.class] && ![@[@"央视", @"卫视", @"地方"] containsObject:o[@"group"]]) return YES;
                return NO;
            }]];
        }
        if (querySnapshot.length) {
            NSString *q = querySnapshot.lowercaseString;
            if (base.count >= 2000) {
                NSArray<NSDictionary *> *ftsHits = [ChannelSQLiteIndex.shared searchChannelsWithQuery:querySnapshot sourceID:@"catalog" limit:300];
                if (ftsHits.count) {
                    NSMutableSet<NSString *> *hitURLs = [NSMutableSet setWithCapacity:ftsHits.count];
                    for (NSDictionary *hit in ftsHits) {
                        NSString *u = [hit[@"url"] isKindOfClass:NSString.class] ? hit[@"url"] : @"";
                        if (u.length) [hitURLs addObject:u];
                    }
                    NSArray *fast = [base filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *o, NSDictionary *b) {
                        NSString *u = [o[@"remoteURL"] isKindOfClass:NSString.class] ? o[@"remoteURL"] : ([o[@"id"] isKindOfClass:NSString.class] ? o[@"id"] : @"");
                        return u.length && [hitURLs containsObject:u];
                    }]];
                    if (fast.count) base = fast;
                }
            }
            base = [base filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *o, NSDictionary *b) {
                NSString *name=[(o[@"name"]?:@"") description];
                NSString *cid=[(o[@"id"]?:@"") description];
                NSString *groupStr=[(o[@"group"]?:@"") description];
                NSString *epgNow=[epgSnapshot[cid][@"now"] isKindOfClass:NSString.class]?epgSnapshot[cid][@"now"]:@"";
                NSString *canonical=[ProfileStore canonicalStationIDForChannel:o]?:@"";
                return [[name lowercaseString] containsString:q] || [[cid lowercaseString] containsString:q] || [[groupStr lowercaseString] containsString:q] || [[epgNow lowercaseString] containsString:q] || [[canonical lowercaseString] containsString:q];
            }]];
        }
        if (catchupOnly) {
            base = [base filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *o, NSDictionary *b) {
                if (![o isKindOfClass:NSDictionary.class]) return NO;
                if (![o[@"remoteURL"] length]) return YES;
                if ([o[@"catchupSource"] isKindOfClass:NSString.class] && [o[@"catchupSource"] length] > 0 && CCTVCatchupSourceEnabled(o, disabled)) return YES;
                NSString *groupKey = CCTVRouteGroupKey(o);
                if (groupKey.length) {
                    for (NSDictionary *candidate in catchupGroupSnapshot[groupKey]) {
                        if (CCTVCatchupSourceEnabled(candidate, disabled) && CCTVCatchupIdentityCompatible(o, candidate)) return YES;
                    }
                }
                NSString *canonical = [ProfileStore canonicalStationIDForChannel:o];
                if (canonical.length) {
                    for (NSDictionary *candidate in catchupCanonicalSnapshot[canonical]) {
                        if (CCTVCatchupSourceEnabled(candidate, disabled) && CCTVCatchupIdentityCompatible(o, candidate)) return YES;
                    }
                }
                return NO;
            }]];
        }
        if (hideDead) {
            base = [base filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *o, NSDictionary *b) {
                NSDictionary *t = telemetrySnapshot[o[@"id"] ?: @""];
                if (!t) return YES;
                return [t[@"ok"] boolValue];
            }]];
        }
        NSArray *sorted = base;
        if (!isRecentsSegment) {
            NSMutableDictionary<NSString *,NSNumber *> *pinRanks=[NSMutableDictionary dictionary];
            for(NSUInteger i=0;i<pinnedSnapshot.count;i++){NSString *pid=pinnedSnapshot[i];if(pid.length&&!pinRanks[pid])pinRanks[pid]=@(i);}
            NSMutableDictionary<NSString *,NSNumber *> *ranks=[NSMutableDictionary dictionary];
            for(NSUInteger index=0;index<favoritesSnapshot.count;index++){id fav=favoritesSnapshot[index];if([fav isKindOfClass:NSString.class]&&!ranks[fav])ranks[fav]=@(index);}
            sorted = [base sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                NSNumber *pLeft=pinRanks[a[@"id"]?:@""],*pRight=pinRanks[b[@"id"]?:@""];
                if(pLeft && pRight)return [pLeft compare:pRight];
                if(pLeft || pRight)return pLeft?NSOrderedAscending:NSOrderedDescending;
                NSNumber *left=ranks[a[@"id"]?:@""],*right=ranks[b[@"id"]?:@""];
                if(left && right)return [left compare:right];
                if(left || right)return left?NSOrderedAscending:NSOrderedDescending;
                if(sortMode==1){NSString *an=[(a[@"name"]?:@"") description],*bn=[(b[@"name"]?:@"") description];return [an localizedCaseInsensitiveCompare:bn];}
                if(sortMode==2){
                    NSDictionary *ta=telemetrySnapshot[a[@"id"]?:@""],*tb=telemetrySnapshot[b[@"id"]?:@""];
                    double ma=([ta[@"ok"] boolValue]&&[(ta[@"mediaFirstByteMs"] ?: ta[@"firstFrameMs"] ?: ta[@"requestMs"]) doubleValue]>0)?[(ta[@"mediaFirstByteMs"] ?: ta[@"firstFrameMs"] ?: ta[@"requestMs"]) doubleValue]:1e9;
                    double mb=([tb[@"ok"] boolValue]&&[(tb[@"mediaFirstByteMs"] ?: tb[@"firstFrameMs"] ?: tb[@"requestMs"]) doubleValue]>0)?[(tb[@"mediaFirstByteMs"] ?: tb[@"firstFrameMs"] ?: tb[@"requestMs"]) doubleValue]:1e9;
                    if(fabs(sampleNow-[ta[@"ts"] doubleValue])>=600)ma=1e9;
                    if(fabs(sampleNow-[tb[@"ts"] doubleValue])>=600)mb=1e9;
                    if(ma!=mb)return ma<mb?NSOrderedAscending:NSOrderedDescending;
                }
                return NSOrderedSame;
            }];
        }
        return sorted;
    };

    void (^commitFiltered)(RootViewController *strongOwner, NSArray *sorted) = ^(RootViewController *strongOwner, NSArray *sorted) {
        strongOwner.shownChannels = sorted;
        if(incremental&&!strongOwner.gridMode&&strongOwner.table.window){
            if(oldShown==nil||strongOwner.table.numberOfSections==0||[strongOwner.table numberOfRowsInSection:0]!=(NSInteger)oldShown.count){[strongOwner.table reloadData];}else{
            HostListDiff *diff=[HostListDiffHelper diffFromOld:oldShown toNew:sorted identityBlock:^NSString *(NSDictionary *channel){
                NSString *cid=[channel[@"id"] isKindOfClass:NSString.class]?channel[@"id"]:@"";
                return cid.length?cid:[NSString stringWithFormat:@"__channel_ptr:%p",channel];
            } isEqualBlock:^BOOL(NSDictionary *oldChannel,NSDictionary *newChannel){return [oldChannel isEqualToDictionary:newChannel];}];
            if(!diff.isEmpty)[strongOwner.table performBatchUpdates:^{
                if(diff.deletedOldIndexes.count){NSMutableArray<NSIndexPath *> *paths=[NSMutableArray array];for(NSNumber *i in diff.deletedOldIndexes)[paths addObject:[NSIndexPath indexPathForRow:i.unsignedIntegerValue inSection:0]];[strongOwner.table deleteRowsAtIndexPaths:paths withRowAnimation:UITableViewRowAnimationAutomatic];}
                if(diff.insertedNewIndexes.count){NSMutableArray<NSIndexPath *> *paths=[NSMutableArray array];for(NSNumber *i in diff.insertedNewIndexes)[paths addObject:[NSIndexPath indexPathForRow:i.unsignedIntegerValue inSection:0]];[strongOwner.table insertRowsAtIndexPaths:paths withRowAnimation:UITableViewRowAnimationAutomatic];}
                for(NSDictionary *move in diff.moves)[strongOwner.table moveRowAtIndexPath:[NSIndexPath indexPathForRow:[move[@"from"] unsignedIntegerValue] inSection:0] toIndexPath:[NSIndexPath indexPathForRow:[move[@"to"] unsignedIntegerValue] inSection:0]];
            } completion:^(__unused BOOL finished){if(strongOwner.table.window&&diff.reloadedNewIndexes.count&&strongOwner.table.numberOfSections>0){NSInteger rowCount=[strongOwner.table numberOfRowsInSection:0];NSMutableArray<NSIndexPath *> *paths=[NSMutableArray array];for(NSNumber *i in diff.reloadedNewIndexes){NSInteger r=i.integerValue;if(r>=0&&r<rowCount)[paths addObject:[NSIndexPath indexPathForRow:r inSection:0]];}if(paths.count)[strongOwner.table reloadRowsAtIndexPaths:paths withRowAnimation:UITableViewRowAnimationAutomatic];}}];}
        }else if (strongOwner.gridMode) {
            [strongOwner.channelGrid reloadData];
            [strongOwner.table reloadData];
        } else [strongOwner.table reloadData];
        if (!strongOwner.gridMode) [strongOwner.channelGrid reloadData];
        NSString *empty=querySnapshot.length?@"没有找到匹配频道":(catchupOnly?@"当前分组下暂无支持回看的频道\n点击下方按钮可查看全部频道":(isRecentsSegment?@"暂无最近观看记录\n点选任意频道即可自动记录上次播放":(favoritesOnly?@"还没有收藏频道\n长按或左滑任意频道即可加入收藏":(subscriptionCatalog?@"暂无订阅频道\n点击下方按钮或右下角更多 → 添加直播订阅":(!nativeEnabled?@"官方频道已关闭\n点击下方按钮可立即启用央视与卫视频道":@"当前分组下暂无可用频道")))));
        strongOwner.channelGrid.backgroundView=sorted.count?nil:[strongOwner buildCatalogEmptyBackgroundViewWithMessage:empty];
        strongOwner.table.backgroundView=sorted.count?nil:[strongOwner buildCatalogEmptyBackgroundViewWithMessage:empty];
    };

    // Small catalogs (<500) filter synchronously (<0.2ms) so shownChannels and layout/contentOffset stay consistent for immediate callers.
    if (allChannelsSnapshot.count < 500) {
        commitFiltered(self, computeFiltered(self));
        return;
    }

    // Large catalogs (>=500): offload FTS index rebuild + filtering onto the serial filterQueue with generation staleness guard.
    dispatch_queue_t filterQueue = objc_getAssociatedObject(self, &CCTVCatalogFilterQueueKey);
    if (!filterQueue) {
        filterQueue = dispatch_queue_create("com.cctvhost.catalog.filter", DISPATCH_QUEUE_SERIAL);
        objc_setAssociatedObject(self, &CCTVCatalogFilterQueueKey, filterQueue, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    NSUInteger lastIndexedVersion = [objc_getAssociatedObject(self, &CCTVCatalogLastIndexedVersionKey) unsignedIntegerValue];
    if (lastIndexedVersion != catalogVersion) {
        objc_setAssociatedObject(self, &CCTVCatalogLastIndexedVersionKey, @(catalogVersion), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        dispatch_async(filterQueue, ^{
            NSMutableArray<NSDictionary *> *rows = [NSMutableArray arrayWithCapacity:allChannelsSnapshot.count];
            for (NSDictionary *ch in allChannelsSnapshot) {
                NSString *name = [ch[@"name"] isKindOfClass:NSString.class] ? ch[@"name"] : @"";
                NSString *url = [ch[@"remoteURL"] isKindOfClass:NSString.class] ? ch[@"remoteURL"] : ([ch[@"id"] isKindOfClass:NSString.class] ? ch[@"id"] : @"");
                if (name.length && url.length) {
                    [rows addObject:@{@"name": name, @"group": [ch[@"group"] isKindOfClass:NSString.class] ? ch[@"group"] : @"", @"url": url}];
                }
            }
            [ChannelSQLiteIndex.shared replaceChannels:rows forSourceID:@"catalog"];
        });
    }

    __weak typeof(self) weakSelf = self;
    dispatch_async(filterQueue, ^{
        RootViewController *owner = weakSelf;
        if (!owner) return;
        NSArray *sorted = computeFiltered(owner);
        dispatch_async(dispatch_get_main_queue(), ^{
            RootViewController *strongOwner = weakSelf;
            if (!strongOwner) return;
            NSUInteger latestGen = [objc_getAssociatedObject(strongOwner, &CCTVCatalogFilterGenerationKey) unsignedIntegerValue];
            if (latestGen != generation) return;
            commitFiltered(strongOwner, sorted);
        });
    });
}
- (void)rememberChannel:(NSDictionary *)ch {
    if (!ch[@"id"]) return;
    NSMutableDictionary *entry = [@{@"id": ch[@"id"],
                                    @"name": ch[@"name"] ?: ch[@"id"],
                                    @"group": ch[@"group"] ?: @"",
                                    @"watchedAt": @(floor(NSDate.date.timeIntervalSince1970))} mutableCopy];
    if ([ch[@"remoteURL"] length]) entry[@"remoteURL"] = ch[@"remoteURL"];
    if ([ch[@"logo"] isKindOfClass:NSString.class] && [ch[@"logo"] length]) entry[@"logo"] = ch[@"logo"];
    NSMutableArray *m = [NSMutableArray arrayWithObject:entry];
    for (NSDictionary *r in self.recents) {
        if (![r[@"id"] isEqualToString:ch[@"id"]] && m.count < 24) [m addObject:r];
    }
    self.recents = m;
    [HostLibraryStore.shared appendRecent:entry];
}

- (void)onPullRefresh {
    if(self.subscriptionCatalog||self.activeTab==3){for(NSString *u in self.subscriptionURLs.allObjects)[self fetchSubscription:u silent:NO];}
    else{self.epgListGeneration++;[self.epgCache removeAllObjects];[self saveEPGCache];if(self.firstRender)[self refreshNowNext];[self applyFilter];[self refreshChannelPreviewSnapshotsForChannels:self.shownChannels force:YES];}
    [self.table.refreshControl endRefreshing];[self.channelGrid.refreshControl endRefreshing];
}
- (void)bumpCatalogIndexVersion { CCTVBumpCatalogVersion(self); }
@end
