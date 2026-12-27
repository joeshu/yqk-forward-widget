#import "RootViewController+CatalogModernUI.h"
#import "RootViewController_Internal.h"
#import "HostChannelGroupPillBar.h"
#import "HostInlineChannelSearchBar.h"
#import "HostLiveMiniPlayerBar.h"
#import "HostChannelSpeedTester.h"
#import "HostGlassActionSheetViewController.h"
#import "HostToastHUD.h"
#import "HostLibraryStore.h"
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>

static const void *kModernPillBarKey = &kModernPillBarKey;
static const void *kModernSearchBarKey = &kModernSearchBarKey;
static const void *kModernSearchVisibleKey = &kModernSearchVisibleKey;
static const void *kModernMiniBarKey = &kModernMiniBarKey;
static const void *kModernSpeedTesterKey = &kModernSpeedTesterKey;
static const void *kModernSpeedBannerKey = &kModernSpeedBannerKey;
static const void *kModernSpeedLabelKey = &kModernSpeedLabelKey;
static const void *kModernHideDeadKey = &kModernHideDeadKey;
static const void *kModernDynamicGroupKey = &kModernDynamicGroupKey;

@implementation RootViewController (CatalogModernUI)

- (HostChannelGroupPillBar *)modernPillBar {
    return objc_getAssociatedObject(self, kModernPillBarKey);
}

- (HostInlineChannelSearchBar *)modernSearchBar {
    return objc_getAssociatedObject(self, kModernSearchBarKey);
}

- (BOOL)modernSearchVisible {
    return [objc_getAssociatedObject(self, kModernSearchVisibleKey) boolValue];
}

- (void)setModernSearchVisible:(BOOL)visible {
    objc_setAssociatedObject(self, kModernSearchVisibleKey, @(visible), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (HostLiveMiniPlayerBar *)modernMiniBar {
    return objc_getAssociatedObject(self, kModernMiniBarKey);
}

- (HostChannelSpeedTester *)modernSpeedTester {
    HostChannelSpeedTester *tester = objc_getAssociatedObject(self, kModernSpeedTesterKey);
    if (!tester) {
        tester = [HostChannelSpeedTester new];
        objc_setAssociatedObject(self, kModernSpeedTesterKey, tester, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return tester;
}

- (UIView *)modernSpeedBanner {
    return objc_getAssociatedObject(self, kModernSpeedBannerKey);
}

- (BOOL)isHideUnreachableChannelsEnabled {
    return [objc_getAssociatedObject(self, kModernHideDeadKey) boolValue];
}

- (void)setHideUnreachableChannelsEnabled:(BOOL)enabled {
    objc_setAssociatedObject(self, kModernHideDeadKey, @(enabled), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (nullable NSString *)selectedDynamicGroupTitle {
    NSString *title = objc_getAssociatedObject(self, kModernDynamicGroupKey);
    return title.length ? title : nil;
}

- (void)clearSelectedDynamicGroupTitle {
    objc_setAssociatedObject(self, kModernDynamicGroupKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
}

- (void)installModernCatalogUI {
    if ([self modernPillBar]) return;
    __weak typeof(self) weakSelf = self;

    HostChannelGroupPillBar *pillBar = [[HostChannelGroupPillBar alloc] initWithFrame:CGRectZero];
    pillBar.onSelectGroup = ^(NSString *groupTitle, NSInteger idx) {
        RootViewController *o = weakSelf;
        if (!o) return;
        NSArray<NSString *> *baseTitles = [o currentCatalogGroupTitles];
        NSUInteger baseIdx = [baseTitles indexOfObject:groupTitle];
        if (baseIdx != NSNotFound) {
            [o clearSelectedDynamicGroupTitle];
            o.groupControl.selectedSegmentIndex = (NSInteger)baseIdx;
            [o onGroupChanged];
        } else {
            objc_setAssociatedObject(o, kModernDynamicGroupKey, groupTitle, OBJC_ASSOCIATION_COPY_NONATOMIC);
            o.favoritesOnly = NO;
            o.recentsOnly = NO;
            o.groupControl.selectedSegmentIndex = 0;
            [o configureCatalogNavigation];
            [o applyFilter];
        }
    };
    pillBar.onOpenAllGroups = ^{
        [weakSelf showGroupMenu];
    };
    pillBar.onClearFilterTag = ^(NSString *filterKey) {
        RootViewController *o = weakSelf;
        if (!o) return;
        if ([filterKey isEqualToString:@"query"]) {
            o.query = @"";
            o.searchController.searchBar.text = @"";
            [[o modernSearchBar] setQueryText:@""];
        } else if ([filterKey isEqualToString:@"catchup"]) {
            o.catchupOnlyFilter = NO;
        } else if ([filterKey isEqualToString:@"sort"]) {
            o.channelSortMode = 0;
            [NSUserDefaults.standardUserDefaults setInteger:0 forKey:@"cctv.channelSortMode.v1"];
        } else if ([filterKey isEqualToString:@"hideDead"]) {
            [o setHideUnreachableChannelsEnabled:NO];
        }
        [o configureCatalogNavigation];
        [o applyFilter];
    };
    [self.view addSubview:pillBar];
    objc_setAssociatedObject(self, kModernPillBarKey, pillBar, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    HostInlineChannelSearchBar *searchBar = [[HostInlineChannelSearchBar alloc] initWithFrame:CGRectZero];
    searchBar.hidden = YES;
    searchBar.onQueryChanged = ^(NSString *query) {
        RootViewController *o = weakSelf;
        if (!o) return;
        o.query = query ?: @"";
        o.searchController.searchBar.text = o.query;
        [o applyFilter];
        [o syncModernCatalogPillBarAndMiniPlayer];
    };
    searchBar.onDismissRequested = ^{
        [weakSelf dismissInlineChannelSearch];
    };
    [self.view addSubview:searchBar];
    objc_setAssociatedObject(self, kModernSearchBarKey, searchBar, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    HostLiveMiniPlayerBar *miniBar = [[HostLiveMiniPlayerBar alloc] initWithFrame:CGRectZero];
    miniBar.hidden = YES;
    miniBar.onTogglePlayPause = ^{
        [weakSelf togglePlayPause];
        [weakSelf syncModernCatalogPillBarAndMiniPlayer];
    };
    miniBar.onToggleMute = ^{
        [weakSelf toggleMute];
        [weakSelf syncModernCatalogPillBarAndMiniPlayer];
    };
    miniBar.onExpandPlayer = ^{
        RootViewController *o = weakSelf;
        if (!o) return;
        o.playerExpanded = YES;
        [o configureCatalogNavigation];
        [o.view setNeedsLayout];
        [o.view layoutIfNeeded];
    };
    miniBar.onSwipeChannelDelta = ^(NSInteger delta) {
        [weakSelf switchToAdjacentChannel:delta];
    };
    [self.view addSubview:miniBar];
    objc_setAssociatedObject(self, kModernMiniBarKey, miniBar, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)presentInlineChannelSearch {
    [self installModernCatalogUI];
    HostInlineChannelSearchBar *bar = [self modernSearchBar];
    [bar setPlaceholderText:(self.subscriptionCatalog ? @"搜索订阅频道名、分组或正在播节目…" : @"搜索 CCTV 频道名、台号或正在播节目…")];
    [bar setQueryText:self.query ?: @""];
    [self setModernSearchVisible:YES];
    bar.hidden = NO;
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    [bar focusInput];
}

- (void)dismissInlineChannelSearch {
    HostInlineChannelSearchBar *bar = [self modernSearchBar];
    [bar dismissKeyboard];
    [self setModernSearchVisible:NO];
    bar.hidden = YES;
    [self.view setNeedsLayout];
}

- (void)setCatalogGridColumns:(NSInteger)columns {
    NSInteger clamped = (columns == 2 || columns == 3 || columns == 4) ? columns : 3;
    CGPoint gridOffset = self.channelGrid.contentOffset;
    self.gridMode = YES;
    self.gridColumns = clamped;
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"channelGridMode"];
    [NSUserDefaults.standardUserDefaults setInteger:clamped forKey:@"cctv.channelGridColumns.v1"];
    [self.channelGrid.collectionViewLayout invalidateLayout];
    [self.channelGrid reloadData];
    [self configureCatalogNavigation];
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    self.channelGrid.contentOffset = gridOffset;
}

- (void)togglePinnedForChannelID:(NSString *)channelID {
    if (!channelID.length) return;
    HostHapticSelection();
    if ([HostLibraryStore.shared isPinned:channelID]) {
        [HostLibraryStore.shared removePinned:channelID];
        [HostToastHUD showText:@"已取消置顶" inView:self.view];
    } else {
        [HostLibraryStore.shared addPinned:channelID];
        [HostToastHUD showText:@"已置顶到列表顶部" inView:self.view];
    }
    [self configureCatalogNavigation];
    [self applyFilter];
}

- (void)syncModernCatalogPillBarAndMiniPlayer {
    HostChannelGroupPillBar *pillBar = [self modernPillBar];
    if (pillBar) {
        NSArray<NSString *> *baseGroups = [self currentCatalogGroupTitles];
        NSMutableArray<NSString *> *allGroups = [baseGroups mutableCopy];
        NSMutableDictionary<NSString *, NSNumber *> *counts = [NSMutableDictionary dictionary];
        NSUInteger totalInTab = 0;
        NSSet *disabled = [NSSet setWithArray:[NSUserDefaults.standardUserDefaults arrayForKey:@"disabledSubscriptions"] ?: @[]];

        for (NSDictionary *ch in self.allChannels) {
            if (![ch isKindOfClass:NSDictionary.class]) continue;
            BOOL remote = [ch[@"remoteURL"] length] > 0;
            if (remote != self.subscriptionCatalog) continue;
            if (remote) {
                NSSet *owners = [NSSet setWithArray:CCTVStringArrayValue(ch[@"subscriptionSources"])];
                NSMutableSet *enabled = [owners mutableCopy];
                [enabled minusSet:disabled];
                if (!enabled.count) continue;
            }
            totalInTab++;
            NSString *grp = [ch[@"group"] isKindOfClass:NSString.class] ? ch[@"group"] : @"";
            if (grp.length) {
                counts[grp] = @([counts[grp] integerValue] + 1);
                if (self.subscriptionCatalog && ![allGroups containsObject:grp] && allGroups.count < 24) {
                    NSUInteger favPos = [allGroups indexOfObject:@"收藏"];
                    if (favPos != NSNotFound) [allGroups insertObject:grp atIndex:favPos];
                    else [allGroups addObject:grp];
                }
            }
        }
        counts[@"全部"] = @(totalInTab);
        counts[@"收藏"] = @(self.favorites.count);
        counts[@"最近"] = @(self.recents.count);

        NSString *dynGroup = [self selectedDynamicGroupTitle];
        NSInteger segIdx = self.groupControl.selectedSegmentIndex;
        NSString *selectedTitle = dynGroup.length ? dynGroup : ((segIdx >= 0 && segIdx < (NSInteger)baseGroups.count) ? baseGroups[(NSUInteger)segIdx] : @"全部");
        [pillBar updateGroups:allGroups counts:counts selectedTitle:selectedTitle];

        NSMutableArray<NSDictionary<NSString *, NSString *> *> *filters = [NSMutableArray array];
        if (self.query.length) {
            [filters addObject:@{@"key": @"query", @"title": [NSString stringWithFormat:@"搜索: %@", self.query]}];
        }
        if (self.catchupOnlyFilter) {
            [filters addObject:@{@"key": @"catchup", @"title": @"仅回看"}];
        }
        if (self.channelSortMode == 1) {
            [filters addObject:@{@"key": @"sort", @"title": @"按名称"}];
        } else if (self.channelSortMode == 2) {
            [filters addObject:@{@"key": @"sort", @"title": @"延迟最快"}];
        }
        if ([self isHideUnreachableChannelsEnabled]) {
            [filters addObject:@{@"key": @"hideDead", @"title": @"已隐藏失效源"}];
        }
        [pillBar updateActiveFilters:filters];
    }

    HostLiveMiniPlayerBar *mini = [self modernMiniBar];
    if (mini && self.channelID.length) {
        NSDictionary *ch = [self channelWithID:self.channelID];
        NSString *nowProg = [self.epgCache[self.channelID][@"now"] isKindOfClass:NSString.class] ? self.epgCache[self.channelID][@"now"] : nil;
        UIImage *logo = ch ? CCTVChannelLogoImage(ch) : nil;
        NSString *playTitle = [self.playPauseBtn titleForState:UIControlStateNormal] ?: @"";
        BOOL paused = [playTitle isEqualToString:@"播放"] || [playTitle isEqualToString:@"继续"] || [playTitle isEqualToString:@"继续播放"];
        NSString *muteTitle = [self.muteBtn titleForState:UIControlStateNormal] ?: @"";
        BOOL muted = [muteTitle isEqualToString:@"发声"];
        [mini updateChannelName:(self.channelName ?: ch[@"name"] ?: @"直播") nowProgram:nowProg logoImage:logo paused:paused muted:muted];
    }
}

- (void)layoutModernCatalogChromeWithTop:(CGFloat)top
                                   width:(CGFloat)w
                                  height:(CGFloat)height
                                    safe:(UIEdgeInsets)safe
                                    tabY:(CGFloat)tabY
                                 catalog:(BOOL)catalog
                            expandedLive:(BOOL)expandedLive
                                contentY:(CGFloat *)ioContentY {
    HostChannelGroupPillBar *pillBar = [self modernPillBar];
    HostInlineChannelSearchBar *searchBar = [self modernSearchBar];
    HostLiveMiniPlayerBar *miniBar = [self modernMiniBar];
    UIView *speedBanner = [self modernSpeedBanner];
    if (!pillBar) return;

    BOOL showPill = catalog && !expandedLive;
    pillBar.hidden = !showPill;
    if (showPill) {
        // 视觉上由液态玻璃胶囊栏接管分组交互，隐藏旧定长 UISegmentedControl 但保留其 frame/selectedSegmentIndex 契约。
        self.groupControl.hidden = YES;
        CGFloat pillH = [pillBar preferredHeightForWidth:MAX(0, w - 24.0)];
        CGRect gFrame = self.groupControl.frame;
        pillBar.frame = CGRectMake(12.0, CGRectGetMinY(gFrame), MAX(0, w - 24.0), pillH);
        self.catalogGroupGlassCard.frame = CGRectInset(pillBar.frame, -2.0, -2.0);
        CGFloat nextY = CGRectGetMaxY(pillBar.frame) + 4.0;
        if (searchBar && [self modernSearchVisible]) {
            CGFloat sh = [searchBar preferredHeight];
            searchBar.hidden = NO;
            searchBar.frame = CGRectMake(12.0, nextY, MAX(0, w - 24.0), sh);
            nextY = CGRectGetMaxY(searchBar.frame) + 4.0;
        } else if (searchBar) {
            searchBar.hidden = YES;
        }
        if (speedBanner && !speedBanner.hidden) {
            speedBanner.frame = CGRectMake(12.0, nextY, MAX(0, w - 24.0), 36.0);
            nextY = CGRectGetMaxY(speedBanner.frame) + 4.0;
        }
        if (ioContentY) *ioContentY = MAX(*ioContentY, nextY);
        [self.view bringSubviewToFront:self.catalogGroupGlassCard];
        [self.view bringSubviewToFront:pillBar];
        if (searchBar && !searchBar.hidden) [self.view bringSubviewToFront:searchBar];
        if (speedBanner && !speedBanner.hidden) [self.view bringSubviewToFront:speedBanner];
    } else {
        if (searchBar) searchBar.hidden = YES;
        if (speedBanner) speedBanner.hidden = YES;
    }

    // 收起播放器时，在央视/频道页底部 Tab 上方展示正在播放迷你胶囊
    BOOL showCatalogMini = catalog && !expandedLive && !self.fullscreen && self.channelID.length > 0 && !self.playerExpanded;
    miniBar.hidden = !showCatalogMini;
    if (showCatalogMini) {
        CGFloat controlsW = 164.0;
        CGFloat maxMiniW = MAX(180.0, w - safe.left - safe.right - controlsW - 34.0);
        CGFloat miniH = 54.0;
        CGFloat miniY = MAX(top + 8.0, tabY - miniH - 12.0);
        miniBar.frame = CGRectMake(safe.left + 12.0, miniY, maxMiniW, miniH);
        [self.view bringSubviewToFront:miniBar];
    }
}

- (void)bringModernCatalogChromeToFront {
    HostChannelGroupPillBar *pillBar = [self modernPillBar];
    HostInlineChannelSearchBar *searchBar = [self modernSearchBar];
    HostLiveMiniPlayerBar *miniBar = [self modernMiniBar];
    UIView *speedBanner = [self modernSpeedBanner];
    if (pillBar && !pillBar.hidden) {
        self.catalogGroupGlassCard.frame = CGRectInset(pillBar.frame, -2.0, -2.0);
        [self.view bringSubviewToFront:self.catalogGroupGlassCard];
        [self.view bringSubviewToFront:pillBar];
    }
    if (searchBar && !searchBar.hidden) [self.view bringSubviewToFront:searchBar];
    if (speedBanner && !speedBanner.hidden) [self.view bringSubviewToFront:speedBanner];
    if (miniBar && !miniBar.hidden) [self.view bringSubviewToFront:miniBar];
}

- (void)reloadModernCatalogThemeAppearance {
    [[self modernPillBar] reloadThemeAppearance];
    [[self modernSearchBar] reloadThemeAppearance];
    [[self modernMiniBar] reloadThemeAppearance];
    UIView *banner = [self modernSpeedBanner];
    if (banner) HostStyleGlassCard(banner, 14.0);
}

- (void)ensureSpeedTestBanner {
    if ([self modernSpeedBanner]) return;
    UIView *banner = [[UIView alloc] initWithFrame:CGRectZero];
    banner.hidden = YES;
    banner.accessibilityIdentifier = @"channel.speedtest.banner";
    HostStyleGlassCard(banner, 14.0);

    UILabel *label = [UILabel new];
    label.font = HostRoundedFont(12.0, UIFontWeightSemibold, UIFontTextStyleCaption1);
    label.textColor = HostText();
    label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    label.frame = CGRectMake(12.0, 0, 200.0, 36.0);
    [banner addSubview:label];

    UIButton *cancelBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [cancelBtn setTitle:@"停止" forState:UIControlStateNormal];
    cancelBtn.titleLabel.font = HostRoundedFont(12.0, UIFontWeightSemibold, UIFontTextStyleCaption1);
    [cancelBtn setTitleColor:HostAccent() forState:UIControlStateNormal];
    cancelBtn.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleHeight;
    cancelBtn.frame = CGRectMake(216.0, 0, 48.0, 36.0);
    [cancelBtn addTarget:self action:@selector(cancelBatchSpeedTest) forControlEvents:UIControlEventTouchUpInside];
    [banner addSubview:cancelBtn];

    [self.view addSubview:banner];
    objc_setAssociatedObject(self, kModernSpeedBannerKey, banner, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, kModernSpeedLabelKey, label, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)startBatchSpeedTestForCurrentGroup {
    NSArray<NSDictionary *> *targets = [self.shownChannels copy] ?: @[];
    if (!targets.count) {
        [HostToastHUD showText:@"当前分组没有可测速频道" inView:self.view];
        return;
    }
    [self ensureSpeedTestBanner];
    UIView *banner = [self modernSpeedBanner];
    UILabel *label = objc_getAssociatedObject(self, kModernSpeedLabelKey);
    banner.hidden = NO;
    label.text = [NSString stringWithFormat:@"测速中 0/%lu…", (unsigned long)targets.count];
    [self.view setNeedsLayout];

    NSMutableDictionary<NSString *, NSString *> *probeURLByID = [NSMutableDictionary dictionaryWithCapacity:targets.count];
    for (NSDictionary *ch in targets) {
        if (![ch isKindOfClass:NSDictionary.class]) continue;
        NSString *cid = [ch[@"id"] description] ?: @"";
        if (cid.length) probeURLByID[cid] = [self primaryProbeURLForChannel:ch] ?: @"";
    }
    __weak typeof(self) weakSelf = self;
    [[self modernSpeedTester] startTestingChannels:targets onProgress:^(NSUInteger completed, NSUInteger total, NSUInteger reachable, NSString * _Nullable channelID, BOOL ok, double latencyMs) {
        RootViewController *o = weakSelf;
        if (!o) return;
        if (channelID.length) {
            if (!o.channelTelemetryStore) o.channelTelemetryStore = [NSMutableDictionary dictionary];
            o.channelTelemetryStore[channelID] = @{
                @"ok": @(ok),
                @"requestMs": @(latencyMs),
                @"mediaFirstByteMs": @(latencyMs),
                @"probeURL": probeURLByID[channelID] ?: @"",
                @"ts": @(NSDate.date.timeIntervalSince1970)
            };
        }
        UILabel *lbl = objc_getAssociatedObject(o, kModernSpeedLabelKey);
        lbl.text = [NSString stringWithFormat:@"测速中 %lu/%lu · 可用 %lu", (unsigned long)completed, (unsigned long)total, (unsigned long)reachable];
        if (completed % 4 == 0 || completed == total) {
            [o reloadActiveCatalogView];
        }
    } onCompletion:^(NSUInteger total, NSUInteger reachable, BOOL cancelled) {
        RootViewController *o = weakSelf;
        if (!o) return;
        UIView *b = [o modernSpeedBanner];
        b.hidden = YES;
        [o.view setNeedsLayout];
        [o reloadActiveCatalogView];
        if (cancelled) {
            [HostToastHUD showText:@"已停止测速" inView:o.view];
        } else {
            [HostToastHUD showText:[NSString stringWithFormat:@"测速完成：%lu/%lu 可用", (unsigned long)reachable, (unsigned long)total] inView:o.view];
        }
    }];
}

- (void)cancelBatchSpeedTest {
    [[self modernSpeedTester] cancel];
    UIView *b = [self modernSpeedBanner];
    if (b) b.hidden = YES;
    [self.view setNeedsLayout];
}

- (UIMenu *)buildModernCatalogMenu {
    __weak typeof(self) w = self;
    NSInteger groupIndex = self.groupControl.selectedSegmentIndex;
    NSString *groupName = [self selectedDynamicGroupTitle] ?: (groupIndex >= 0 && groupIndex < self.groupControl.numberOfSegments ? [self.groupControl titleForSegmentAtIndex:groupIndex] : @"全部");

    UIAction *search = [UIAction actionWithTitle:@"搜索频道" image:[UIImage systemImageNamed:@"magnifyingglass"] identifier:@"channel.catalog.search" handler:^(__unused UIAction *a) {
        [w showCatalogSearch];
    }];
    UIAction *group = [UIAction actionWithTitle:[NSString stringWithFormat:@"频道分组 · %@", groupName] image:[UIImage systemImageNamed:@"line.3.horizontal.decrease.circle"] identifier:@"channel.catalog.groups" handler:^(__unused UIAction *a) {
        [w showGroupMenu];
    }];
    UIAction *hide = [UIAction actionWithTitle:(self.playerExpanded ? @"收起播放器" : @"展开播放器") image:[UIImage systemImageNamed:@"play.rectangle"] identifier:@"channel.catalog.toggle-player" handler:^(__unused UIAction *a) {
        w.playerExpanded = !w.playerExpanded;
        [w configureCatalogNavigation];
        [w.view setNeedsLayout];
    }];

    // 子菜单 1：显示、布局与排序（直接单选，告别循环盲切）
    UIAction *layoutList = [UIAction actionWithTitle:@"列表布局" image:[UIImage systemImageNamed:@"list.bullet"] identifier:@"channel.layout.list" handler:^(__unused UIAction *a) {
        if (w.gridMode) [w toggleCatalogLayout];
    }];
    layoutList.state = !self.gridMode ? UIMenuElementStateOn : UIMenuElementStateOff;

    UIAction *col2 = [UIAction actionWithTitle:@"2 列大预览卡" image:[UIImage systemImageNamed:@"square.grid.2x2"] identifier:@"channel.grid.columns.2" handler:^(__unused UIAction *a) {
        [w setCatalogGridColumns:2];
    }];
    col2.state = (self.gridMode && self.gridColumns == 2) ? UIMenuElementStateOn : UIMenuElementStateOff;

    UIAction *col3 = [UIAction actionWithTitle:@"3 列标准网格" image:[UIImage systemImageNamed:@"square.grid.3x3"] identifier:@"channel.grid.columns.3" handler:^(__unused UIAction *a) {
        [w setCatalogGridColumns:3];
    }];
    col3.state = (self.gridMode && self.gridColumns == 3) ? UIMenuElementStateOn : UIMenuElementStateOff;

    UIAction *col4 = [UIAction actionWithTitle:@"4 列紧凑网格" image:[UIImage systemImageNamed:@"square.grid.4x3.fill"] identifier:@"channel.grid.columns.toggle" handler:^(__unused UIAction *a) {
        [w toggleCatalogColumns];
    }];
    col4.state = (self.gridMode && self.gridColumns == 4) ? UIMenuElementStateOn : UIMenuElementStateOff;

    UIAction *sortDefault = [UIAction actionWithTitle:@"默认顺序" image:[UIImage systemImageNamed:@"list.number"] identifier:@"channel.sort.default" handler:^(__unused UIAction *a) {
        w.channelSortMode = 0;
        [NSUserDefaults.standardUserDefaults setInteger:0 forKey:@"cctv.channelSortMode.v1"];
        [w configureCatalogNavigation];
        [w applyFilter];
    }];
    sortDefault.state = (self.channelSortMode == 0) ? UIMenuElementStateOn : UIMenuElementStateOff;

    UIAction *sortName = [UIAction actionWithTitle:@"按名称排序" image:[UIImage systemImageNamed:@"textformat.abc"] identifier:@"channel.sort.name" handler:^(__unused UIAction *a) {
        w.channelSortMode = 1;
        [NSUserDefaults.standardUserDefaults setInteger:1 forKey:@"cctv.channelSortMode.v1"];
        [w configureCatalogNavigation];
        [w applyFilter];
    }];
    sortName.state = (self.channelSortMode == 1) ? UIMenuElementStateOn : UIMenuElementStateOff;

    UIAction *sortLatency = [UIAction actionWithTitle:@"按延迟最快排序" image:[UIImage systemImageNamed:@"bolt.horizontal"] identifier:@"channel.catalog.sort" handler:^(__unused UIAction *a) {
        w.channelSortMode = 2;
        [NSUserDefaults.standardUserDefaults setInteger:2 forKey:@"cctv.channelSortMode.v1"];
        [w configureCatalogNavigation];
        [w applyFilter];
    }];
    sortLatency.state = (self.channelSortMode == 2) ? UIMenuElementStateOn : UIMenuElementStateOff;

    UIAction *catchupFilter = [UIAction actionWithTitle:@"仅看支持回看" image:[UIImage systemImageNamed:@"clock.arrow.circlepath"] identifier:@"channel.catalog.catchup-only" handler:^(__unused UIAction *a) {
        w.catchupOnlyFilter = !w.catchupOnlyFilter;
        [w configureCatalogNavigation];
        [w applyFilter];
    }];
    catchupFilter.state = self.catchupOnlyFilter ? UIMenuElementStateOn : UIMenuElementStateOff;

    UIAction *hideDead = [UIAction actionWithTitle:@"隐藏失效/超时频道" image:[UIImage systemImageNamed:@"eye.slash"] identifier:@"channel.catalog.hide-dead" handler:^(__unused UIAction *a) {
        [w setHideUnreachableChannelsEnabled:![w isHideUnreachableChannelsEnabled]];
        [w configureCatalogNavigation];
        [w applyFilter];
    }];
    hideDead.state = [self isHideUnreachableChannelsEnabled] ? UIMenuElementStateOn : UIMenuElementStateOff;

    UIMenu *layoutInline = [UIMenu menuWithTitle:@"" image:nil identifier:@"channel.display.layout" options:UIMenuOptionsDisplayInline children:@[layoutList, col2, col3, col4]];
    UIMenu *sortInline = [UIMenu menuWithTitle:@"" image:nil identifier:@"channel.display.sort" options:UIMenuOptionsDisplayInline children:@[sortDefault, sortName, sortLatency]];
    UIMenu *filterInline = [UIMenu menuWithTitle:@"" image:nil identifier:@"channel.display.filter" options:UIMenuOptionsDisplayInline children:@[catchupFilter, hideDead]];
    UIMenu *displaySubmenu = [UIMenu menuWithTitle:@"显示与排序" image:[UIImage systemImageNamed:@"slider.horizontal.3"] identifier:@"channel.catalog.submenu.display" options:0 children:@[layoutInline, sortInline, filterInline]];

    // 子菜单 2：订阅与片库工具
    UIAction *speedTest = [UIAction actionWithTitle:@"批量测速当前分组" image:[UIImage systemImageNamed:@"gauge.with.dots.needle.67percent"] identifier:@"channel.catalog.speedtest" handler:^(__unused UIAction *a) {
        [w startBatchSpeedTestForCurrentGroup];
    }];
    UIAction *castCenter = [UIAction actionWithTitle:@"投屏中心" image:[UIImage systemImageNamed:@"airplayvideo"] identifier:@"channel.catalog.cast.center" handler:^(__unused UIAction *a) {
        [w showCastingCenter];
    }];
    castCenter.subtitle = @"AirPlay / 局域网电视";
    UIAction *favorites = [UIAction actionWithTitle:(self.favoritesOnly ? @"显示全部频道" : @"查看收藏频道") image:[UIImage systemImageNamed:@"star.fill"] identifier:@"channel.catalog.favorites" handler:^(__unused UIAction *a) {
        [w clearSelectedDynamicGroupTitle];
        w.recentsOnly = NO;
        w.favoritesOnly = !w.favoritesOnly;
        NSUInteger favIdx = [[w currentCatalogGroupTitles] indexOfObject:@"收藏"];
        w.groupControl.selectedSegmentIndex = (w.favoritesOnly && favIdx != NSNotFound) ? (NSInteger)favIdx : 0;
        [w configureCatalogNavigation];
        [w applyFilter];
    }];
    UIAction *history = [UIAction actionWithTitle:@"最近观看" image:[UIImage systemImageNamed:@"clock"] identifier:@"channel.catalog.history" handler:^(__unused UIAction *a) {
        [w showHistory];
    }];
    UIAction *manageFav = [UIAction actionWithTitle:@"整理收藏" image:[UIImage systemImageNamed:@"heart"] identifier:@"channel.catalog.manage-fav" handler:^(__unused UIAction *a) {
        [w showFavoriteManager];
    }];
    NSMutableArray<UIMenuElement *> *toolsItems = [NSMutableArray arrayWithObjects:speedTest, castCenter, favorites, history, manageFav, nil];
    if (self.subscriptionCatalog) {
        UIAction *add = [UIAction actionWithTitle:@"添加订阅" image:[UIImage systemImageNamed:@"plus"] identifier:@"channel.catalog.add-sub" handler:^(__unused UIAction *a) {
            [w addSubscription];
        }];
        UIAction *manageSubs = [UIAction actionWithTitle:@"管理订阅源" image:[UIImage systemImageNamed:@"dot.radiowaves.left.and.right"] identifier:@"channel.catalog.manage-subscriptions" handler:^(__unused UIAction *a) {
            [w manageSubscriptions];
        }];
        [toolsItems insertObject:add atIndex:1];
        [toolsItems insertObject:manageSubs atIndex:2];
    }
    UIMenu *toolsSubmenu = [UIMenu menuWithTitle:@"工具与订阅" image:[UIImage systemImageNamed:@"wrench.and.screwdriver"] identifier:@"channel.catalog.submenu.tools" options:0 children:toolsItems];

    NSMutableArray<UIMenuElement *> *sections = [NSMutableArray array];
    if (self.channelID.length) {
        BOOL favorite = [self.favorites containsObject:self.channelID];
        BOOL pinned = [HostLibraryStore.shared isPinned:self.channelID];
        UIAction *playing = [UIAction actionWithTitle:@"返回正在播放" image:[UIImage systemImageNamed:@"play.circle"] identifier:@"channel.catalog.playing" handler:^(__unused UIAction *a) {
            if (!w.channelID.length) return;
            [w selectBottomTab:(id)w.bottomBar.arrangedSubviews[w.currentRemoteURL.length ? 1 : 0]];
            w.playerExpanded = YES;
            [w configureCatalogNavigation];
            [w.view setNeedsLayout];
            dispatch_async(dispatch_get_main_queue(), ^{ [w scrollCatalogToPlayingChannel]; });
        }];
        UIAction *currentFavorite = [UIAction actionWithTitle:(favorite ? @"取消收藏当前频道" : @"收藏当前频道") image:[UIImage systemImageNamed:(favorite ? @"star.slash" : @"star.fill")] identifier:@"channel.catalog.current-fav" handler:^(__unused UIAction *a) {
            [w toggleCurrentFavorite];
        }];
        UIAction *currentPin = [UIAction actionWithTitle:(pinned ? @"取消置顶当前频道" : @"置顶当前频道") image:[UIImage systemImageNamed:(pinned ? @"pin.slash" : @"pin.fill")] identifier:@"channel.catalog.current-pin" handler:^(__unused UIAction *a) {
            [w togglePinnedForChannelID:w.channelID];
        }];
        UIAction *shot = [UIAction actionWithTitle:@"直播画面截图" image:[UIImage systemImageNamed:@"camera"] identifier:@"channel.catalog.screenshot" handler:^(__unused UIAction *a) {
            [w captureLivePlaybackScreenshot];
        }];
        UIAction *playbackInfo = [UIAction actionWithTitle:@"播放信息" image:[UIImage systemImageNamed:@"info.circle"] identifier:@"channel.catalog.info" handler:^(__unused UIAction *a) {
            [w showPlaybackInfo];
        }];
        [sections addObject:[UIMenu menuWithTitle:@"" image:nil identifier:@"channel.catalog.section.current" options:UIMenuOptionsDisplayInline children:@[playing, hide, shot, currentFavorite, currentPin, playbackInfo]]];
    } else {
        [sections addObject:[UIMenu menuWithTitle:@"" image:nil identifier:@"channel.catalog.section.player" options:UIMenuOptionsDisplayInline children:@[hide]]];
    }

    [sections addObject:[UIMenu menuWithTitle:@"" image:nil identifier:@"channel.catalog.section.browse" options:UIMenuOptionsDisplayInline children:@[search, group, displaySubmenu, toolsSubmenu]]];

    UIAction *refresh = [UIAction actionWithTitle:(self.subscriptionCatalog ? @"刷新播放列表" : @"刷新当前列表") image:[UIImage systemImageNamed:@"arrow.clockwise"] identifier:@"channel.catalog.refresh" handler:^(__unused UIAction *a) {
        [w onPullRefresh];
    }];
    NSMutableArray<UIAction *> *maint = [NSMutableArray arrayWithObject:refresh];
    if (self.recentsOnly && self.recents.count) {
        UIAction *clearRecents = [UIAction actionWithTitle:@"清空最近观看记录" image:[UIImage systemImageNamed:@"trash"] identifier:@"channel.catalog.recents.clear" handler:^(__unused UIAction *a) {
            [w confirmClearRecentChannels];
        }];
        clearRecents.attributes = UIMenuElementAttributesDestructive;
        [maint addObject:clearRecents];
    }
    [sections addObject:[UIMenu menuWithTitle:@"" image:nil identifier:@"channel.catalog.section.maintenance" options:UIMenuOptionsDisplayInline children:maint]];
    return [UIMenu menuWithTitle:@"" children:sections];
}

#pragma mark - 直播截图（MPV + AVPlayer CoreGraphics + 液态玻璃保存/分享）

- (void)live_savedScreenshot:(UIImage *)image didFinishSavingWithError:(NSError *)error contextInfo:(void *)contextInfo {
    dispatch_async(dispatch_get_main_queue(), ^{
        [HostToastHUD showText:(error ? @"保存相册失败，请检查相册权限" : @"截图已保存到相册") inView:self.view];
    });
}

- (void)presentLiveScreenshotSheet:(UIImage *)img {
    if (!img) return;
    __weak typeof(self) weakSelf = self;
    HostGlassSheetAction *saveAction = [HostGlassSheetAction actionWithTitle:@"保存到相册" subtitle:@"将当前直播画面写入系统相册" value:nil icon:@"square.and.arrow.down" tint:nil destructive:NO selected:NO handler:^{
        RootViewController *o = weakSelf;
        if (!o) return;
        UIImageWriteToSavedPhotosAlbum(img, o, @selector(live_savedScreenshot:didFinishSavingWithError:contextInfo:), NULL);
    }];
    HostGlassSheetAction *shareAction = [HostGlassSheetAction actionWithTitle:@"分享截图" subtitle:@"通过系统分享面板发送或隔空投送" value:nil icon:@"square.and.arrow.up" tint:nil destructive:NO selected:NO handler:^{
        RootViewController *o = weakSelf;
        if (!o) return;
        UIActivityViewController *av = [[UIActivityViewController alloc] initWithActivityItems:@[img] applicationActivities:nil];
        av.popoverPresentationController.sourceView = o.view;
        av.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(o.view.bounds), CGRectGetMidY(o.view.bounds), 1, 1);
        [o presentViewController:av animated:YES completion:nil];
    }];
    [HostGlassActionSheetViewController presentOn:self
                                            title:@"直播截图成功"
                                         subtitle:self.channelName
                                        badgeText:nil
                                       badgeColor:nil
                                         sections:@[[HostGlassSheetSection sectionWithTitle:nil actions:@[saveAction, shareAction]]]
                                       sourceView:self.view];
}

- (void)captureLivePlaybackScreenshot {
    __weak typeof(self) weakSelf = self;
    if ([self.remoteAdapter isKindOfClass:MediaPlaybackMPVAdapter.class]) {
        [(MediaPlaybackMPVAdapter *)self.remoteAdapter captureScreenshotWithCompletion:^(UIImage *img, NSError *err) {
            RootViewController *o = weakSelf;
            if (!o) return;
            if (!img) {
                [HostToastHUD showText:(err.localizedDescription ?: @"截图失败，请在播放中重试") inView:o.view];
                return;
            }
            [o presentLiveScreenshotSheet:img];
        }];
        return;
    }
    AVPlayerItem *item = self.avPlayer.currentItem;
    if (item) {
        AVPlayerItemVideoOutput *videoOutput = nil;
        for (AVPlayerItemOutput *out in item.outputs) {
            if ([out isKindOfClass:AVPlayerItemVideoOutput.class]) {
                videoOutput = (AVPlayerItemVideoOutput *)out;
                break;
            }
        }
        if (!videoOutput) {
            videoOutput = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:@{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)}];
            [item addOutput:videoOutput];
        }
        CMTime now = [item currentTime];
        if (CMTIME_IS_NUMERIC(now)) {
            CVPixelBufferRef pb = [videoOutput copyPixelBufferForItemTime:now itemTimeForDisplay:NULL];
            if (pb) {
                UIImage *img = nil;
                if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
                    void *base = CVPixelBufferGetBaseAddress(pb);
                    size_t bpr = CVPixelBufferGetBytesPerRow(pb);
                    size_t pw = CVPixelBufferGetWidth(pb);
                    size_t ph = CVPixelBufferGetHeight(pb);
                    if (base && pw > 0 && ph > 0) {
                        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                        CGContextRef cgCtx = CGBitmapContextCreate(base, pw, ph, 8, bpr, cs, kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
                        if (cgCtx) {
                            CGImageRef cgImg = CGBitmapContextCreateImage(cgCtx);
                            if (cgImg) {
                                img = [UIImage imageWithCGImage:cgImg];
                                CGImageRelease(cgImg);
                            }
                            CGContextRelease(cgCtx);
                        }
                        CGColorSpaceRelease(cs);
                    }
                    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
                }
                CVPixelBufferRelease(pb);
                if (img) {
                    [self presentLiveScreenshotSheet:img];
                    return;
                }
            }
        }
    }
    if (self.playerBox && !self.playerBox.hidden && CGRectGetWidth(self.playerBox.bounds) > 10) {
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithBounds:self.playerBox.bounds];
        UIImage *snap = [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *ctx) {
            [self.playerBox drawViewHierarchyInRect:self.playerBox.bounds afterScreenUpdates:NO];
        }];
        if (snap) {
            [self presentLiveScreenshotSheet:snap];
            return;
        }
    }
    [HostToastHUD showText:@"当前画面暂不可截取，请在播放中重试" inView:self.view];
}

@end
