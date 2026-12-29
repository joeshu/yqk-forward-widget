#import "HostLiveOverlayDrawerViewController.h"
#import "HostTheme.h"

static NSString * const kHostChannelOverridesKey = @"cctv.channelOverrides.v1";

@interface HostLiveOverlayDrawerViewController () <UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate>
@property (nonatomic, strong) UIControl *scrimView;
@property (nonatomic, strong) UIView *panelContainer;
@property (nonatomic, strong) UIVisualEffectView *panelGlass;
@property (nonatomic, strong) UISegmentedControl *tabs;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UIView *keypadContainer;
@property (nonatomic, strong) UILabel *keypadDisplay;
@property (nonatomic, copy) NSString *keypadBuffer;
@property (nonatomic, strong) UIView *controlsContainer;
@property (nonatomic, strong) UISlider *timeshiftSlider;
@property (nonatomic, strong) UILabel *timeshiftLabel;
@property (nonatomic, copy) NSArray<NSDictionary *> *filteredChannels;
@property (nonatomic, assign) BOOL dismissing;
- (void)dismissDrawer;
- (void)dismissWithCompletion:(nullable dispatch_block_t)completion;
- (void)tabChanged;
- (void)applyFilter:(NSString *)query;
- (void)syncTabVisibility;
- (void)saveOverrideKey:(NSString *)key value:(id)value;
- (void)keypadTapped:(UIButton *)sender;
- (void)timeshiftChanged:(UISlider *)sender;
- (void)toggleDVRTapped;
- (void)toggleStatsTapped;
- (void)dlnaTapped;
- (void)overrideEngineChanged:(UISegmentedControl *)seg;
@end

@implementation HostLiveOverlayDrawerViewController

+ (void)presentFrom:(UIViewController *)presenter configure:(void (^)(HostLiveOverlayDrawerViewController *drawer))configure {
    if (!presenter) return;
    HostLiveOverlayDrawerViewController *drawer = [HostLiveOverlayDrawerViewController new];
    drawer.modalPresentationStyle = UIModalPresentationOverCurrentContext;
    drawer.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    if (configure) configure(drawer);
    [presenter presentViewController:drawer animated:NO completion:nil];
}

- (void)reloadThemeAppearance {
    self.overrideUserInterfaceStyle = HostSelectedInterfaceStyle();
    if (!self.isViewLoaded) return;
    self.view.overrideUserInterfaceStyle = self.overrideUserInterfaceStyle;
    if (self.panelGlass) HostApplyLiquidGlassToEffectView(self.panelGlass, NO, YES, HostGlassTint());
    [self.tableView reloadData];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if ([self.traitCollection hasDifferentColorAppearanceComparedToTraitCollection:previousTraitCollection]) {
        [self reloadThemeAppearance];
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = HostSelectedInterfaceStyle();
    self.view.backgroundColor = UIColor.clearColor;
    self.keypadBuffer = @"";

    UIControl *scrim = [UIControl new];
    scrim.translatesAutoresizingMaskIntoConstraints = NO;
    scrim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.38];
    scrim.alpha = 0.0;
    [scrim addTarget:self action:@selector(dismissDrawer) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:scrim];
    self.scrimView = scrim;

    UIView *panelContainer = [UIView new];
    panelContainer.translatesAutoresizingMaskIntoConstraints = NO;
    panelContainer.accessibilityIdentifier = @"live.drawer.panel";
    HostApplyContinuousCorners(panelContainer, kHostRadiusHero);
    panelContainer.clipsToBounds = YES;
    panelContainer.transform = CGAffineTransformMakeTranslation(350.0, 0.0);
    [self.view addSubview:panelContainer];
    self.panelContainer = panelContainer;

    UISwipeGestureRecognizer *swipe = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(dismissDrawer)];
    swipe.direction = UISwipeGestureRecognizerDirectionRight;
    [panelContainer addGestureRecognizer:swipe];

    UIVisualEffectView *glass = HostMakeLiquidGlassView(NO, YES, HostGlassTint(), kHostRadiusHero);
    glass.translatesAutoresizingMaskIntoConstraints = NO;
    [panelContainer addSubview:glass];
    self.panelGlass = glass;

    UIView *content = [UIView new];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [panelContainer addSubview:content];

    UILabel *titleLabel = [UILabel new];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = self.currentChannelName.length ? self.currentChannelName : @"直播控制抽屉";
    HostConfigureScaledLabel(titleLabel, HostFontSection(), HostText());
    [content addSubview:titleLabel];

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [closeBtn setImage:[UIImage systemImageNamed:@"xmark.circle.fill"] forState:UIControlStateNormal];
    closeBtn.tintColor = HostSecondaryText();
    closeBtn.accessibilityLabel = @"关闭直播控制抽屉";
    closeBtn.accessibilityIdentifier = @"live.drawer.close";
    HostInstallPressFeedback(closeBtn);
    [closeBtn addTarget:self action:@selector(dismissDrawer) forControlEvents:UIControlEventTouchUpInside];
    [content addSubview:closeBtn];

    UISegmentedControl *tabs = [[UISegmentedControl alloc] initWithItems:@[@"频道", @"数字切台", @"录制与设置"]];
    tabs.translatesAutoresizingMaskIntoConstraints = NO;
    tabs.selectedSegmentIndex = 0;
    tabs.accessibilityIdentifier = @"live.drawer.tabs";
    [tabs addTarget:self action:@selector(tabChanged) forControlEvents:UIControlEventValueChanged];
    [content addSubview:tabs];
    self.tabs = tabs;

    // Channels tab
    UISearchBar *sb = [UISearchBar new];
    sb.translatesAutoresizingMaskIntoConstraints = NO;
    sb.searchBarStyle = UISearchBarStyleMinimal;
    sb.placeholder = @"搜索频道 / 分组";
    sb.delegate = self;
    [content addSubview:sb];
    self.searchBar = sb;

    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    tv.backgroundColor = UIColor.clearColor;
    tv.separatorColor = HostSeparator();
    tv.rowHeight = UITableViewAutomaticDimension;
    tv.estimatedRowHeight = 48.0;
    tv.dataSource = self;
    tv.delegate = self;
    [content addSubview:tv];
    self.tableView = tv;

    // Keypad tab
    UIView *keypad = [UIView new];
    keypad.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:keypad];
    self.keypadContainer = keypad;

    UILabel *display = [UILabel new];
    display.translatesAutoresizingMaskIntoConstraints = NO;
    display.text = @"输入台号";
    display.textAlignment = NSTextAlignmentCenter;
    HostConfigureScaledLabel(display, HostFontMetric(28.0, UIFontWeightSemibold), HostText());
    [keypad addSubview:display];
    self.keypadDisplay = display;

    UIStackView *grid = [UIStackView new];
    grid.translatesAutoresizingMaskIntoConstraints = NO;
    grid.axis = UILayoutConstraintAxisVertical;
    grid.spacing = 10.0;
    grid.distribution = UIStackViewDistributionFillEqually;
    [keypad addSubview:grid];

    NSArray<NSArray<NSString *> *> *rows = @[
        @[@"1", @"2", @"3"],
        @[@"4", @"5", @"6"],
        @[@"7", @"8", @"9"],
        @[@"清除", @"0", @"跳转"]
    ];
    for (NSArray<NSString *> *rowTitles in rows) {
        UIStackView *rowStack = [UIStackView new];
        rowStack.axis = UILayoutConstraintAxisHorizontal;
        rowStack.spacing = 10.0;
        rowStack.distribution = UIStackViewDistributionFillEqually;
        for (NSString *t in rowTitles) {
            UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
            HostApplyContinuousCorners(btn, kHostRadiusChip);
            btn.backgroundColor = HostRaisedSurface();
            [btn setTitle:t forState:UIControlStateNormal];
            [btn setTitleColor:HostText() forState:UIControlStateNormal];
            btn.titleLabel.font = HostFontMetric(18.0, UIFontWeightSemibold);
            btn.titleLabel.adjustsFontForContentSizeCategory = YES;
            HostInstallPressFeedback(btn);
            [btn addTarget:self action:@selector(keypadTapped:) forControlEvents:UIControlEventTouchUpInside];
            [rowStack addArrangedSubview:btn];
        }
        [grid addArrangedSubview:rowStack];
    }

    // Controls tab (timeshift + DVR + overrides + stats + DLNA)
    UIView *ctrl = [UIView new];
    ctrl.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:ctrl];
    self.controlsContainer = ctrl;

    UIStackView *ctrlStack = [UIStackView new];
    ctrlStack.translatesAutoresizingMaskIntoConstraints = NO;
    ctrlStack.axis = UILayoutConstraintAxisVertical;
    ctrlStack.spacing = kHostSpaceMD;
    [ctrl addSubview:ctrlStack];

    UILabel *tsLabel = [UILabel new];
    tsLabel.text = self.timeshiftDuration > 0
        ? [NSString stringWithFormat:@"时移回看（落后 %.0f 秒）", self.timeshiftOffset]
        : @"当前频道时移范围：按直播实时播放";
    HostConfigureScaledLabel(tsLabel, HostFontCaption(), HostSecondaryText());
    [ctrlStack addArrangedSubview:tsLabel];
    self.timeshiftLabel = tsLabel;

    UISlider *tsSlider = [UISlider new];
    tsSlider.minimumValue = 0;
    tsSlider.maximumValue = (float)MAX(1.0, self.timeshiftDuration);
    tsSlider.value = (float)MIN(MAX(0, self.timeshiftOffset), MAX(1.0, self.timeshiftDuration));
    tsSlider.enabled = (self.timeshiftDuration > 0);
    [tsSlider addTarget:self action:@selector(timeshiftChanged:) forControlEvents:UIControlEventValueChanged];
    [ctrlStack addArrangedSubview:tsSlider];
    self.timeshiftSlider = tsSlider;

    UIButton *dvrBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    HostApplyContinuousCorners(dvrBtn, kHostRadiusChip);
    dvrBtn.backgroundColor = self.recordingActive ? UIColor.systemRedColor : HostAccent();
    dvrBtn.accessibilityIdentifier = @"live.drawer.dvr";
    [dvrBtn setTitle:(self.recordingActive ? @"停止录制并保存到本地媒体库" : @"开始录制直播 (DVR)") forState:UIControlStateNormal];
    [dvrBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    dvrBtn.titleLabel.font = HostFontSection();
    dvrBtn.titleLabel.adjustsFontForContentSizeCategory = YES;
    [dvrBtn.heightAnchor constraintEqualToConstant:kHostMinTouchTarget].active = YES;
    HostInstallPressFeedback(dvrBtn);
    [dvrBtn addTarget:self action:@selector(toggleDVRTapped) forControlEvents:UIControlEventTouchUpInside];
    [ctrlStack addArrangedSubview:dvrBtn];

    UIButton *statsBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    HostApplyContinuousCorners(statsBtn, kHostRadiusChip);
    statsBtn.backgroundColor = HostRaisedSurface();
    statsBtn.accessibilityIdentifier = @"live.drawer.stats";
    [statsBtn setTitle:(self.statsHUDEnabled ? @"隐藏统计 HUD" : @"显示统计 HUD") forState:UIControlStateNormal];
    [statsBtn setTitleColor:HostText() forState:UIControlStateNormal];
    statsBtn.titleLabel.font = HostFontBody();
    statsBtn.titleLabel.adjustsFontForContentSizeCategory = YES;
    [statsBtn.heightAnchor constraintEqualToConstant:kHostMinTouchTarget].active = YES;
    HostInstallPressFeedback(statsBtn);
    [statsBtn addTarget:self action:@selector(toggleStatsTapped) forControlEvents:UIControlEventTouchUpInside];
    [ctrlStack addArrangedSubview:statsBtn];

    UIButton *dlnaBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    HostApplyContinuousCorners(dlnaBtn, kHostRadiusChip);
    dlnaBtn.backgroundColor = HostRaisedSurface();
    dlnaBtn.accessibilityIdentifier = @"live.drawer.dlna";
    [dlnaBtn setTitle:@"DLNA 投屏" forState:UIControlStateNormal];
    [dlnaBtn setTitleColor:HostText() forState:UIControlStateNormal];
    dlnaBtn.titleLabel.font = HostFontBody();
    dlnaBtn.titleLabel.adjustsFontForContentSizeCategory = YES;
    [dlnaBtn.heightAnchor constraintEqualToConstant:kHostMinTouchTarget].active = YES;
    HostInstallPressFeedback(dlnaBtn);
    [dlnaBtn addTarget:self action:@selector(dlnaTapped) forControlEvents:UIControlEventTouchUpInside];
    [ctrlStack addArrangedSubview:dlnaBtn];

    UIButton *shotBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [shotBtn setTitle:@"直播画面截图" forState:UIControlStateNormal];
    [shotBtn setImage:[UIImage systemImageNamed:@"camera"] forState:UIControlStateNormal];
    HostStylePillButton(shotBtn, NO);
    shotBtn.titleLabel.font = HostFontBody();
    shotBtn.titleLabel.adjustsFontForContentSizeCategory = YES;
    [shotBtn.heightAnchor constraintEqualToConstant:kHostMinTouchTarget].active = YES;
    shotBtn.accessibilityIdentifier = @"live.drawer.screenshot";
    HostInstallPressFeedback(shotBtn);
    [shotBtn addTarget:self action:@selector(screenshotTapped) forControlEvents:UIControlEventTouchUpInside];
    [ctrlStack addArrangedSubview:shotBtn];

    UILabel *ovrLabel = [UILabel new];
    ovrLabel.text = @"当前频道专属解码偏好";
    HostConfigureScaledLabel(ovrLabel, HostFontCaption(), HostSecondaryText());
    [ctrlStack addArrangedSubview:ovrLabel];

    UISegmentedControl *engineSeg = [[UISegmentedControl alloc] initWithItems:@[@"默认", @"AVPlayer", @"MPV"]];
    NSDictionary *allOverrides = [NSUserDefaults.standardUserDefaults dictionaryForKey:kHostChannelOverridesKey] ?: @{};
    NSDictionary *curOvr = self.currentChannelID.length ? allOverrides[self.currentChannelID] : nil;
    NSString *eng = curOvr[@"engine"] ?: @"default";
    engineSeg.selectedSegmentIndex = [eng isEqualToString:@"avplayer"] ? 1 : ([eng isEqualToString:@"mpv"] ? 2 : 0);
    [engineSeg addTarget:self action:@selector(overrideEngineChanged:) forControlEvents:UIControlEventValueChanged];
    [ctrlStack addArrangedSubview:engineSeg];

    [NSLayoutConstraint activateConstraints:@[
        [scrim.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [scrim.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [scrim.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scrim.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],

        [panelContainer.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:kHostSpaceMD],
        [panelContainer.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-kHostSpaceMD],
        [panelContainer.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-kHostSpaceMD],
        [panelContainer.widthAnchor constraintEqualToConstant:330.0],

        [glass.topAnchor constraintEqualToAnchor:panelContainer.topAnchor],
        [glass.bottomAnchor constraintEqualToAnchor:panelContainer.bottomAnchor],
        [glass.leadingAnchor constraintEqualToAnchor:panelContainer.leadingAnchor],
        [glass.trailingAnchor constraintEqualToAnchor:panelContainer.trailingAnchor],

        [content.topAnchor constraintEqualToAnchor:panelContainer.topAnchor],
        [content.bottomAnchor constraintEqualToAnchor:panelContainer.bottomAnchor],
        [content.leadingAnchor constraintEqualToAnchor:panelContainer.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:panelContainer.trailingAnchor],

        [titleLabel.topAnchor constraintEqualToAnchor:content.topAnchor constant:14.0],
        [titleLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:kHostSpaceLG],
        [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:closeBtn.leadingAnchor constant:-kHostSpaceSM],
        [closeBtn.centerYAnchor constraintEqualToAnchor:titleLabel.centerYAnchor],
        [closeBtn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-kHostSpaceMD],
        [closeBtn.widthAnchor constraintEqualToConstant:kHostMinTouchTarget],
        [closeBtn.heightAnchor constraintEqualToConstant:kHostMinTouchTarget],

        [tabs.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:kHostSpaceMD],
        [tabs.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:kHostSpaceMD],
        [tabs.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-kHostSpaceMD],

        [sb.topAnchor constraintEqualToAnchor:tabs.bottomAnchor constant:6.0],
        [sb.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:kHostSpaceSM],
        [sb.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-kHostSpaceSM],

        [tv.topAnchor constraintEqualToAnchor:sb.bottomAnchor constant:2.0],
        [tv.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [tv.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [tv.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-kHostSpaceSM],

        [keypad.topAnchor constraintEqualToAnchor:tabs.bottomAnchor constant:14.0],
        [keypad.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:kHostSpaceLG],
        [keypad.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-kHostSpaceLG],
        [keypad.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-kHostSpaceLG],

        [display.topAnchor constraintEqualToAnchor:keypad.topAnchor constant:kHostSpaceSM],
        [display.leadingAnchor constraintEqualToAnchor:keypad.leadingAnchor],
        [display.trailingAnchor constraintEqualToAnchor:keypad.trailingAnchor],
        [display.heightAnchor constraintEqualToConstant:48.0],

        [grid.topAnchor constraintEqualToAnchor:display.bottomAnchor constant:kHostSpaceLG],
        [grid.leadingAnchor constraintEqualToAnchor:keypad.leadingAnchor],
        [grid.trailingAnchor constraintEqualToAnchor:keypad.trailingAnchor],
        [grid.bottomAnchor constraintLessThanOrEqualToAnchor:keypad.bottomAnchor],
        [grid.heightAnchor constraintEqualToConstant:230.0],

        [ctrl.topAnchor constraintEqualToAnchor:tabs.bottomAnchor constant:14.0],
        [ctrl.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:kHostSpaceLG],
        [ctrl.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-kHostSpaceLG],
        [ctrl.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-kHostSpaceLG],

        [ctrlStack.topAnchor constraintEqualToAnchor:ctrl.topAnchor],
        [ctrlStack.leadingAnchor constraintEqualToAnchor:ctrl.leadingAnchor],
        [ctrlStack.trailingAnchor constraintEqualToAnchor:ctrl.trailingAnchor],
    ]];

    [self applyFilter:@""];
    [self syncTabVisibility];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    HostAnimateSpring(0.34, 0.84, 0.2, ^{
        self.scrimView.alpha = 1.0;
        self.panelContainer.transform = CGAffineTransformIdentity;
    }, nil);
}

- (void)tabChanged {
    HostHapticSelection();
    [self syncTabVisibility];
}

- (void)syncTabVisibility {
    HostLiveDrawerTab tab = (HostLiveDrawerTab)self.tabs.selectedSegmentIndex;
    self.searchBar.hidden = (tab != HostLiveDrawerTabChannels);
    self.tableView.hidden = (tab != HostLiveDrawerTabChannels);
    self.keypadContainer.hidden = (tab != HostLiveDrawerTabKeypad);
    self.controlsContainer.hidden = (tab != HostLiveDrawerTabControls);
}

- (void)applyFilter:(NSString *)query {
    NSString *q = [query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
    if (!q.length) {
        self.filteredChannels = self.channels ?: @[];
    } else {
        NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
        for (NSDictionary *ch in self.channels) {
            NSString *name = [[ch[@"name"] description] lowercaseString] ?: @"";
            NSString *group = [[ch[@"group"] description] lowercaseString] ?: @"";
            if ([name containsString:q] || [group containsString:q]) [out addObject:ch];
        }
        self.filteredChannels = out;
    }
    [self.tableView reloadData];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    [self applyFilter:searchText ?: @""];
}

- (void)keypadTapped:(UIButton *)sender {
    HostHapticSelection();
    NSString *title = [sender titleForState:UIControlStateNormal];
    if ([title isEqualToString:@"清除"]) {
        self.keypadBuffer = @"";
        self.keypadDisplay.text = @"输入台号";
    } else if ([title isEqualToString:@"跳转"]) {
        NSInteger number = self.keypadBuffer.integerValue;
        if (number > 0) {
            [self dismissWithCompletion:^{
                if (self.onJumpChannelNumber) self.onJumpChannelNumber(number);
            }];
        }
    } else if (self.keypadBuffer.length < 4) {
        self.keypadBuffer = [self.keypadBuffer stringByAppendingString:title];
        self.keypadDisplay.text = self.keypadBuffer;
    }
}

- (void)timeshiftChanged:(UISlider *)sender {
    NSTimeInterval offset = sender.value;
    self.timeshiftLabel.text = [NSString stringWithFormat:@"时移回看（落后 %.0f 秒）", offset];
    if (self.onSeekTimeshift) self.onSeekTimeshift(offset);
}

- (void)toggleDVRTapped {
    HostHapticImpactMedium();
    BOOL nextStart = !self.recordingActive;
    [self dismissWithCompletion:^{
        if (self.onToggleRecording) self.onToggleRecording(nextStart);
    }];
}

- (void)toggleStatsTapped {
    HostHapticSelection();
    BOOL next = !self.statsHUDEnabled;
    [self dismissWithCompletion:^{
        if (self.onToggleStatsHUD) self.onToggleStatsHUD(next);
    }];
}

- (void)dlnaTapped {
    HostHapticImpactLight();
    [self dismissWithCompletion:^{
        if (self.onOpenDLNACast) self.onOpenDLNACast();
    }];
}

- (void)overrideEngineChanged:(UISegmentedControl *)seg {
    HostHapticSelection();
    NSString *val = seg.selectedSegmentIndex == 1 ? @"avplayer" : (seg.selectedSegmentIndex == 2 ? @"mpv" : @"default");
    [self saveOverrideKey:@"engine" value:val];
}

- (void)saveOverrideKey:(NSString *)key value:(id)value {
    if (!self.currentChannelID.length || !key.length) return;
    NSMutableDictionary *all = [[NSUserDefaults.standardUserDefaults dictionaryForKey:kHostChannelOverridesKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *entry = [all[self.currentChannelID] isKindOfClass:NSDictionary.class]
        ? [all[self.currentChannelID] mutableCopy] : [NSMutableDictionary dictionary];
    if (!value || value == NSNull.null || [value isEqual:@"default"]) {
        [entry removeObjectForKey:key];
    } else {
        entry[key] = value;
    }
    all[self.currentChannelID] = entry;
    [NSUserDefaults.standardUserDefaults setObject:all forKey:kHostChannelOverridesKey];
    if (self.onSaveChannelOverride) self.onSaveChannelOverride(self.currentChannelID, entry);
}

- (void)dismissDrawer {
    HostHapticImpactLight();
    [self dismissWithCompletion:nil];
}

- (void)dismissWithCompletion:(nullable dispatch_block_t)completion {
    if (self.dismissing) return;
    self.dismissing = YES;
    HostAnimateSpring(0.24, 0.90, 0.1, ^{
        self.scrimView.alpha = 0.0;
        self.panelContainer.transform = CGAffineTransformMakeTranslation(350.0, 0.0);
    }, ^(BOOL finished) {
        [self dismissViewControllerAnimated:NO completion:completion];
    });
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.filteredChannels.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cid = @"HostLiveDrawerCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid];
        cell.backgroundColor = UIColor.clearColor;
        HostConfigureScaledLabel(cell.textLabel, HostFontBody(), HostText());
        HostConfigureScaledLabel(cell.detailTextLabel, HostFontCaption(), HostSecondaryText());
    }
    NSDictionary *ch = self.filteredChannels[(NSUInteger)indexPath.row];
    BOOL current = (self.currentChannelID.length && [[ch[@"id"] description] isEqualToString:self.currentChannelID]);
    cell.textLabel.text = [ch[@"name"] description] ?: @"频道";
    cell.textLabel.textColor = current ? HostAccent() : HostText();
    cell.detailTextLabel.text = [ch[@"group"] description] ?: @"";
    cell.tintColor = HostAccent();
    cell.accessoryType = current ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    HostHapticSelection();
    NSDictionary *ch = self.filteredChannels[(NSUInteger)indexPath.row];
    [self dismissWithCompletion:^{
        if (self.onSelectChannel) self.onSelectChannel(ch);
    }];
}

- (void)screenshotTapped {
    HostHapticSelection();
    dispatch_block_t cb = self.onCaptureScreenshot;
    [self dismissWithCompletion:^{
        if (cb) cb();
    }];
}

@end
