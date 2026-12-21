#import "HostLiveOverlayDrawerViewController.h"
#import "HostTheme.h"

static NSString * const kHostChannelOverridesKey = @"cctv.channelOverrides.v1";

@interface HostLiveOverlayDrawerViewController () <UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate>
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
- (void)dismissDrawer;
- (void)applyFilter:(NSString *)query;
- (void)syncTabVisibility;
- (void)saveOverrideKey:(NSString *)key value:(id)value;
@end

@implementation HostLiveOverlayDrawerViewController

+ (void)presentFrom:(UIViewController *)presenter configure:(void (^)(HostLiveOverlayDrawerViewController *drawer))configure {
    if (!presenter) return;
    HostLiveOverlayDrawerViewController *drawer = [HostLiveOverlayDrawerViewController new];
    drawer.modalPresentationStyle = UIModalPresentationOverCurrentContext;
    drawer.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    if (configure) configure(drawer);
    [presenter presentViewController:drawer animated:YES completion:nil];
}

- (void)reloadThemeAppearance {
    self.overrideUserInterfaceStyle = HostSelectedInterfaceStyle();
    if (!self.isViewLoaded) return;
    self.view.overrideUserInterfaceStyle = self.overrideUserInterfaceStyle;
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
    self.view.backgroundColor = [UIColor colorWithWhite:0 alpha:0.35];
    self.keypadBuffer = @"";

    UIControl *scrim = [UIControl new];
    scrim.translatesAutoresizingMaskIntoConstraints = NO;
    [scrim addTarget:self action:@selector(dismissDrawer) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:scrim];

    UIView *panelContainer = [UIView new];
    panelContainer.translatesAutoresizingMaskIntoConstraints = NO;
    panelContainer.layer.cornerRadius = 22.0;
    panelContainer.layer.cornerCurve = kCACornerCurveContinuous;
    panelContainer.clipsToBounds = YES;
    [self.view addSubview:panelContainer];

    UIVisualEffectView *glass = HostMakeLiquidGlassView(NO, YES, HostGlassTint(), 22.0);
    glass.translatesAutoresizingMaskIntoConstraints = NO;
    [panelContainer addSubview:glass];

    UIView *content = [UIView new];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [panelContainer addSubview:content];

    UILabel *titleLabel = [UILabel new];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = self.currentChannelName.length ? self.currentChannelName : @"直播控制抽屉";
    titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    titleLabel.textColor = HostText();
    [content addSubview:titleLabel];

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [closeBtn setImage:[UIImage systemImageNamed:@"xmark.circle.fill"] forState:UIControlStateNormal];
    closeBtn.tintColor = HostSecondaryText();
    [closeBtn addTarget:self action:@selector(dismissDrawer) forControlEvents:UIControlEventTouchUpInside];
    [content addSubview:closeBtn];

    UISegmentedControl *tabs = [[UISegmentedControl alloc] initWithItems:@[@"频道", @"数字切台", @"录制与设置"]];
    tabs.translatesAutoresizingMaskIntoConstraints = NO;
    tabs.selectedSegmentIndex = 0;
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
    display.font = [UIFont monospacedDigitSystemFontOfSize:28 weight:UIFontWeightSemibold];
    display.textAlignment = NSTextAlignmentCenter;
    display.textColor = HostText();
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
            btn.layer.cornerRadius = 12.0;
            btn.backgroundColor = HostRaisedSurface();
            [btn setTitle:t forState:UIControlStateNormal];
            [btn setTitleColor:HostText() forState:UIControlStateNormal];
            btn.titleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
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
    ctrlStack.spacing = 12.0;
    [ctrl addSubview:ctrlStack];

    UILabel *tsLabel = [UILabel new];
    tsLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    tsLabel.textColor = HostSecondaryText();
    tsLabel.text = self.timeshiftDuration > 0
        ? [NSString stringWithFormat:@"时移回看（落后 %.0f 秒）", self.timeshiftOffset]
        : @"当前频道时移范围：按直播实时播放";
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
    dvrBtn.layer.cornerRadius = 12.0;
    dvrBtn.backgroundColor = self.recordingActive ? UIColor.systemRedColor : HostAccent();
    [dvrBtn setTitle:(self.recordingActive ? @"停止录制并保存到本地媒体库" : @"开始录制直播 (DVR)") forState:UIControlStateNormal];
    [dvrBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [dvrBtn.heightAnchor constraintEqualToConstant:44.0].active = YES;
    [dvrBtn addTarget:self action:@selector(toggleDVRTapped) forControlEvents:UIControlEventTouchUpInside];
    [ctrlStack addArrangedSubview:dvrBtn];

    UIButton *statsBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    statsBtn.layer.cornerRadius = 12.0;
    statsBtn.backgroundColor = HostRaisedSurface();
    [statsBtn setTitle:(self.statsHUDEnabled ? @"隐藏统计 HUD" : @"显示统计 HUD") forState:UIControlStateNormal];
    [statsBtn setTitleColor:HostText() forState:UIControlStateNormal];
    [statsBtn.heightAnchor constraintEqualToConstant:44.0].active = YES;
    [statsBtn addTarget:self action:@selector(toggleStatsTapped) forControlEvents:UIControlEventTouchUpInside];
    [ctrlStack addArrangedSubview:statsBtn];

    UIButton *dlnaBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    dlnaBtn.layer.cornerRadius = 12.0;
    dlnaBtn.backgroundColor = HostRaisedSurface();
    [dlnaBtn setTitle:@"DLNA 投屏" forState:UIControlStateNormal];
    [dlnaBtn setTitleColor:HostText() forState:UIControlStateNormal];
    [dlnaBtn.heightAnchor constraintEqualToConstant:44.0].active = YES;
    [dlnaBtn addTarget:self action:@selector(dlnaTapped) forControlEvents:UIControlEventTouchUpInside];
    [ctrlStack addArrangedSubview:dlnaBtn];

    UILabel *ovrLabel = [UILabel new];
    ovrLabel.text = @"当前频道专属解码偏好";
    ovrLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    ovrLabel.textColor = HostSecondaryText();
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

        [panelContainer.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12.0],
        [panelContainer.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-12.0],
        [panelContainer.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-12.0],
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
        [titleLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0],
        [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:closeBtn.leadingAnchor constant:-8.0],
        [closeBtn.centerYAnchor constraintEqualToAnchor:titleLabel.centerYAnchor],
        [closeBtn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12.0],
        [closeBtn.widthAnchor constraintEqualToConstant:32.0],
        [closeBtn.heightAnchor constraintEqualToConstant:32.0],

        [tabs.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:12.0],
        [tabs.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12.0],
        [tabs.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12.0],

        [sb.topAnchor constraintEqualToAnchor:tabs.bottomAnchor constant:6.0],
        [sb.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:8.0],
        [sb.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-8.0],

        [tv.topAnchor constraintEqualToAnchor:sb.bottomAnchor constant:2.0],
        [tv.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [tv.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [tv.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-8.0],

        [keypad.topAnchor constraintEqualToAnchor:tabs.bottomAnchor constant:14.0],
        [keypad.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0],
        [keypad.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0],
        [keypad.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-16.0],

        [display.topAnchor constraintEqualToAnchor:keypad.topAnchor constant:8.0],
        [display.leadingAnchor constraintEqualToAnchor:keypad.leadingAnchor],
        [display.trailingAnchor constraintEqualToAnchor:keypad.trailingAnchor],
        [display.heightAnchor constraintEqualToConstant:48.0],

        [grid.topAnchor constraintEqualToAnchor:display.bottomAnchor constant:16.0],
        [grid.leadingAnchor constraintEqualToAnchor:keypad.leadingAnchor],
        [grid.trailingAnchor constraintEqualToAnchor:keypad.trailingAnchor],
        [grid.bottomAnchor constraintLessThanOrEqualToAnchor:keypad.bottomAnchor],
        [grid.heightAnchor constraintEqualToConstant:230.0],

        [ctrl.topAnchor constraintEqualToAnchor:tabs.bottomAnchor constant:14.0],
        [ctrl.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0],
        [ctrl.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0],
        [ctrl.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-16.0],

        [ctrlStack.topAnchor constraintEqualToAnchor:ctrl.topAnchor],
        [ctrlStack.leadingAnchor constraintEqualToAnchor:ctrl.leadingAnchor],
        [ctrlStack.trailingAnchor constraintEqualToAnchor:ctrl.trailingAnchor],
    ]];

    [self applyFilter:@""];
    [self syncTabVisibility];
}

- (void)tabChanged {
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
    NSString *title = [sender titleForState:UIControlStateNormal];
    if ([title isEqualToString:@"清除"]) {
        self.keypadBuffer = @"";
        self.keypadDisplay.text = @"输入台号";
    } else if ([title isEqualToString:@"跳转"]) {
        NSInteger number = self.keypadBuffer.integerValue;
        if (number > 0) {
            [self dismissViewControllerAnimated:YES completion:^{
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
    BOOL nextStart = !self.recordingActive;
    [self dismissViewControllerAnimated:YES completion:^{
        if (self.onToggleRecording) self.onToggleRecording(nextStart);
    }];
}

- (void)toggleStatsTapped {
    BOOL next = !self.statsHUDEnabled;
    [self dismissViewControllerAnimated:YES completion:^{
        if (self.onToggleStatsHUD) self.onToggleStatsHUD(next);
    }];
}

- (void)dlnaTapped {
    [self dismissViewControllerAnimated:YES completion:^{
        if (self.onOpenDLNACast) self.onOpenDLNACast();
    }];
}

- (void)overrideEngineChanged:(UISegmentedControl *)seg {
    NSString *val = seg.selectedSegmentIndex == 1 ? @"avplayer" : (seg.selectedSegmentIndex == 2 ? @"mpv" : @"default");
    [self saveOverrideKey:@"engine" value:val];
}

- (void)saveOverrideKey:(NSString *)key value:(id)value {
    if (!self.currentChannelID.length || !key.length) return;
    NSMutableDictionary *all = [[NSUserDefaults.standardUserDefaults dictionaryForKey:kHostChannelOverridesKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *entry = [all[self.currentChannelID] isKindOfClass:NSDictionary.class]
        ? [all[self.currentChannelID] mutableCopy] : [NSMutableDictionary dictionary];
    entry[key] = value ?: NSNull.null;
    if ([value isEqual:@"default"]) [entry removeObjectForKey:key];
    all[self.currentChannelID] = entry;
    [NSUserDefaults.standardUserDefaults setObject:all forKey:kHostChannelOverridesKey];
    if (self.onSaveChannelOverride) self.onSaveChannelOverride(self.currentChannelID, entry);
}

- (void)dismissDrawer {
    [self dismissViewControllerAnimated:YES completion:nil];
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
        cell.textLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        cell.textLabel.textColor = HostText();
        cell.detailTextLabel.font = [UIFont systemFontOfSize:11];
        cell.detailTextLabel.textColor = HostSecondaryText();
    }
    NSDictionary *ch = self.filteredChannels[(NSUInteger)indexPath.row];
    cell.textLabel.text = [ch[@"name"] description] ?: @"频道";
    cell.detailTextLabel.text = [ch[@"group"] description] ?: @"";
    NSString *cidStr = [ch[@"id"] description] ?: @"";
    cell.accessoryType = (self.currentChannelID.length && [cidStr isEqualToString:self.currentChannelID])
        ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *ch = self.filteredChannels[(NSUInteger)indexPath.row];
    [self dismissViewControllerAnimated:YES completion:^{
        if (self.onSelectChannel) self.onSelectChannel(ch);
    }];
}

@end
