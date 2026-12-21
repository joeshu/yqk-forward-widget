#import "HostVODFullscreenDrawerViewController.h"
#import "HostTheme.h"

@interface HostVODFullscreenDrawerViewController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UIVisualEffectView *panelGlass;
@property (nonatomic, strong) UISegmentedControl *tabs;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, copy) NSArray<NSDictionary *> *rows;
- (void)rebuildRows;
- (void)dismissDrawer;
@end

@implementation HostVODFullscreenDrawerViewController

+ (void)presentFrom:(UIViewController *)presenter configure:(void (^)(HostVODFullscreenDrawerViewController *drawer))configure {
    if (!presenter) return;
    HostVODFullscreenDrawerViewController *drawer = [HostVODFullscreenDrawerViewController new];
    drawer.modalPresentationStyle = UIModalPresentationOverCurrentContext;
    drawer.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    if (configure) configure(drawer);
    [presenter presentViewController:drawer animated:YES completion:nil];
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
    self.view.backgroundColor = [UIColor colorWithWhite:0 alpha:0.35];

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
    self.panelGlass = glass;

    UIView *content = [UIView new];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [panelContainer addSubview:content];

    UILabel *titleLabel = [UILabel new];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = @"播放面板";
    titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    titleLabel.textColor = HostText();
    [content addSubview:titleLabel];

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [closeBtn setImage:[UIImage systemImageNamed:@"xmark.circle.fill"] forState:UIControlStateNormal];
    closeBtn.tintColor = HostSecondaryText();
    closeBtn.accessibilityLabel = @"关闭抽屉";
    [closeBtn addTarget:self action:@selector(dismissDrawer) forControlEvents:UIControlEventTouchUpInside];
    [content addSubview:closeBtn];

    UISegmentedControl *tabs = [[UISegmentedControl alloc] initWithItems:@[@"选集", @"线路", @"音画", @"工具"]];
    tabs.translatesAutoresizingMaskIntoConstraints = NO;
    tabs.selectedSegmentIndex = 0;
    [tabs addTarget:self action:@selector(tabChanged) forControlEvents:UIControlEventValueChanged];
    [content addSubview:tabs];
    self.tabs = tabs;

    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    tv.backgroundColor = UIColor.clearColor;
    tv.separatorColor = HostSeparator();
    tv.dataSource = self;
    tv.delegate = self;
    [content addSubview:tv];
    self.tableView = tv;

    [NSLayoutConstraint activateConstraints:@[
        [scrim.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [scrim.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [scrim.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scrim.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],

        [panelContainer.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12.0],
        [panelContainer.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-12.0],
        [panelContainer.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-12.0],
        [panelContainer.widthAnchor constraintEqualToConstant:320.0],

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
        [closeBtn.centerYAnchor constraintEqualToAnchor:titleLabel.centerYAnchor],
        [closeBtn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12.0],
        [closeBtn.widthAnchor constraintEqualToConstant:32.0],
        [closeBtn.heightAnchor constraintEqualToConstant:32.0],

        [tabs.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:12.0],
        [tabs.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12.0],
        [tabs.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12.0],

        [tv.topAnchor constraintEqualToAnchor:tabs.bottomAnchor constant:8.0],
        [tv.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [tv.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [tv.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-8.0],
    ]];
    [self rebuildRows];
}

- (void)tabChanged {
    [self rebuildRows];
    [self.tableView reloadData];
}

- (void)rebuildRows {
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    switch ((HostVODDrawerTab)self.tabs.selectedSegmentIndex) {
        case HostVODDrawerTabEpisodes: {
            [self.episodes enumerateObjectsUsingBlock:^(NSDictionary *ep, NSUInteger idx, BOOL *stop) {
                NSString *name = [ep[@"name"] isKindOfClass:NSString.class] ? ep[@"name"] : [NSString stringWithFormat:@"第 %lu 集", (unsigned long)(idx + 1)];
                [items addObject:@{@"title": name, @"kind": @"episode", @"index": @(idx), @"selected": @((NSInteger)idx == self.selectedEpisodeIndex)}];
            }];
            break;
        }
        case HostVODDrawerTabRoutes: {
            [self.lines enumerateObjectsUsingBlock:^(NSDictionary *line, NSUInteger idx, BOOL *stop) {
                NSString *name = [line[@"name"] isKindOfClass:NSString.class] ? line[@"name"] : [NSString stringWithFormat:@"线路 %lu", (unsigned long)(idx + 1)];
                [items addObject:@{@"title": [NSString stringWithFormat:@"线路 · %@", name], @"kind": @"line", @"index": @(idx), @"selected": @((NSInteger)idx == self.selectedLineIndex)}];
            }];
            [self.qualities enumerateObjectsUsingBlock:^(NSDictionary *q, NSUInteger idx, BOOL *stop) {
                NSString *name = [q[@"name"] isKindOfClass:NSString.class] ? q[@"name"] : [NSString stringWithFormat:@"画质 %lu", (unsigned long)(idx + 1)];
                [items addObject:@{@"title": [NSString stringWithFormat:@"画质 · %@", name], @"kind": @"quality", @"index": @(idx), @"selected": @((NSInteger)idx == self.selectedQualityIndex)}];
            }];
            break;
        }
        case HostVODDrawerTabAV: {
            for (NSNumber *rate in @[@0.75, @1.0, @1.25, @1.5, @2.0, @3.0]) {
                [items addObject:@{@"title": [NSString stringWithFormat:@"倍速 %.2gx", rate.doubleValue], @"kind": @"rate", @"value": rate}];
            }
            [self.chapters enumerateObjectsUsingBlock:^(NSDictionary *ch, NSUInteger idx, BOOL *stop) {
                NSString *name = [ch[@"title"] isKindOfClass:NSString.class] ? ch[@"title"] : [NSString stringWithFormat:@"章节 %lu", (unsigned long)(idx + 1)];
                [items addObject:@{@"title": [NSString stringWithFormat:@"章节 · %@", name], @"kind": @"chapter", @"index": @(idx)}];
            }];
            break;
        }
        case HostVODDrawerTabTools: {
            [items addObject:@{@"title": self.statsHUDEnabled ? @"隐藏统计 HUD" : @"显示统计 HUD", @"kind": @"stats"}];
            [items addObject:@{@"title": @"DLNA 投屏", @"kind": @"dlna"}];
            [items addObject:@{@"title": @"截图并分享", @"kind": @"screenshot"}];
            [items addObject:@{@"title": @"A-B 复读切换", @"kind": @"abloop"}];
            [items addObject:@{@"title": @"定时关闭 · 30 分钟", @"kind": @"sleep", @"value": @30}];
            [items addObject:@{@"title": @"定时关闭 · 60 分钟", @"kind": @"sleep", @"value": @60}];
            [items addObject:@{@"title": @"取消定时关闭", @"kind": @"sleep", @"value": @0}];
            break;
        }
    }
    self.rows = items;
}

- (void)dismissDrawer {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.rows.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cid = @"HostVODDrawerCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cid];
        cell.backgroundColor = UIColor.clearColor;
        cell.textLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        cell.textLabel.textColor = HostText();
    }
    NSDictionary *row = self.rows[(NSUInteger)indexPath.row];
    cell.textLabel.text = row[@"title"];
    cell.accessoryType = [row[@"selected"] boolValue] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *row = self.rows[(NSUInteger)indexPath.row];
    NSString *kind = row[@"kind"];
    NSInteger idx = [row[@"index"] integerValue];
    [self dismissViewControllerAnimated:YES completion:^{
        if ([kind isEqualToString:@"episode"] && self.onSelectEpisode) self.onSelectEpisode(idx);
        else if ([kind isEqualToString:@"line"] && self.onSelectLine) self.onSelectLine(idx);
        else if ([kind isEqualToString:@"quality"] && self.onSelectQuality) self.onSelectQuality(idx);
        else if ([kind isEqualToString:@"chapter"] && self.onSelectChapter) self.onSelectChapter(idx);
        else if ([kind isEqualToString:@"rate"] && self.onSelectRate) self.onSelectRate([row[@"value"] doubleValue]);
        else if ([kind isEqualToString:@"stats"] && self.onToggleStatsHUD) self.onToggleStatsHUD(!self.statsHUDEnabled);
        else if ([kind isEqualToString:@"dlna"] && self.onOpenDLNACast) self.onOpenDLNACast();
        else if ([kind isEqualToString:@"screenshot"] && self.onCaptureScreenshot) self.onCaptureScreenshot();
        else if ([kind isEqualToString:@"abloop"] && self.onToggleABLoop) self.onToggleABLoop();
        else if ([kind isEqualToString:@"sleep"] && self.onSelectSleepMinutes) self.onSelectSleepMinutes([row[@"value"] integerValue]);
    }];
}

@end
