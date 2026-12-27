#import "ServicesViewController.h"
#import "HostTheme.h"
#import "HostGlassActionSheetViewController.h"
#import "HostToolbar.h"
#import "HostLocalPort.h"
#import "PluginLogStore.h"
#import "PyHost.h"
#import "ServiceEditorViewController.h"
#import "ServiceStore.h"
#import "M3UParser.h"
#import "ProfileStore.h"
static NSString *ServiceEngineName(NSDictionary *service){return [service[@"engine"] isEqual:@"node"]?@"Node.js Mobile":([service[@"engine"] isEqual:@"javascript"]?@"JavaScriptCore":@"Python");}
static NSString *ServiceProtocolName(NSDictionary *service){
    NSString *protocol=service[@"protocol"]?:@"";
    NSDictionary *names=@{@"catvod-spider":@"CatPaw JS Spider",@"catvod-js":@"CatVod / TVBox JS",@"drpy":@"drpy 规则",@"iptv-extractor":@"IPTV JS Extractor",@"catpaw-http":@"CatPaw Node 服务",@"widget-extractor":@"Widget 影视解析脚本",@"nanotv-service-v2":@"NanoTV 实时频道服务",@"hamo-source-v3":@"Hamo v3 影视源",@"cctvhost.media/1":@"CCTVHost JS API",@"python-spider":@"Python Spider",@"python-http":@"Python HTTP 服务"};
    NSString *name=names[protocol]?: (protocol.length?protocol:@"未识别");
    NSDictionary *manifest=[service[@"manifest"] isKindOfClass:NSDictionary.class]?service[@"manifest"]:@{};
    NSString *moduleType=manifest[@"moduleType"];
    if(moduleType.length)name=[name stringByAppendingFormat:@" · %@",[moduleType isEqual:@"esm"]?@"ESM":([moduleType isEqual:@"commonjs"]?@"CommonJS":@"脚本")];
    return name;
}
static NSString *ServiceFormatDateWithPattern(NSDate *date, NSString *pattern) {
    if (!date || !pattern.length) return @"";
    static NSMutableDictionary<NSString *, NSDateFormatter *> *formatters = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ formatters = [NSMutableDictionary dictionary]; });
    @synchronized(formatters) {
        NSDateFormatter *fmt = formatters[pattern];
        if (!fmt) {
            fmt = [NSDateFormatter new];
            fmt.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
            fmt.dateFormat = pattern;
            formatters[pattern] = fmt;
        }
        return [fmt stringFromDate:date] ?: @"";
    }
}
static NSString *ServiceHealthDisplay(NSDictionary *snapshot){
    NSString *result=[snapshot[@"result"] isKindOfClass:NSString.class]?snapshot[@"result"]:@"";
    NSTimeInterval checked=[snapshot[@"checkedAt"] doubleValue];
    if(!checked||!result.length)return result;
    NSString *stamp=ServiceFormatDateWithPattern([NSDate dateWithTimeIntervalSince1970:checked],@"MM-dd HH:mm");
    if(!stamp.length||[result containsString:stamp]||[result containsString:@"最近 HTTP 响应"])return result;
    return [NSString stringWithFormat:@"%@ · %@",result,stamp];
}
static NSString *ServiceResolvedVersionText(NSDictionary *service){
    NSDictionary *manifest=[service[@"manifest"] isKindOfClass:NSDictionary.class]?service[@"manifest"]:@{};
    id rawVersion=manifest[@"version"]?:manifest[@"pluginVersion"]?:service[@"version"];
    if([rawVersion isKindOfClass:NSString.class]&&[(NSString *)rawVersion length])return (NSString *)rawVersion;
    if([rawVersion isKindOfClass:NSNumber.class])return [(NSNumber *)rawVersion stringValue];
    NSString *codePath=[ServiceStore codePath:service];
    if(codePath.length){
        static NSCache<NSString *,NSString *> *versionCache=nil;
        static dispatch_once_t verCacheOnce;
        dispatch_once(&verCacheOnce,^{versionCache=[NSCache new];versionCache.countLimit=128;});
        NSString *cacheKey=[NSString stringWithFormat:@"%@|%@",codePath,service[@"updated"]?:@0];
        NSString *cachedVer=[versionCache objectForKey:cacheKey];
        if(cachedVer)return cachedVer;
        NSData *headData=[NSData dataWithContentsOfFile:codePath options:NSDataReadingMappedIfSafe error:NULL];
        if(headData.length){
            NSUInteger sliceLen=MIN((NSUInteger)4096,headData.length);
            NSString *head=[[NSString alloc] initWithBytes:headData.bytes length:sliceLen encoding:NSUTF8StringEncoding];
            if(head.length){
                static NSRegularExpression *verRe=nil;
                static dispatch_once_t onceToken;
                dispatch_once(&onceToken,^{
                    verRe=[NSRegularExpression regularExpressionWithPattern:@"(?:__version__|VERSION|@version|version)\\s*[:=]?\\s*['\"]?([0-9]+(?:\\.[0-9]+){1,3})['\"]?" options:NSRegularExpressionCaseInsensitive error:NULL];
                });
                NSTextCheckingResult *m=[verRe firstMatchInString:head options:0 range:NSMakeRange(0,head.length)];
                if(m&&m.numberOfRanges>1){
                    NSString *found=[head substringWithRange:[m rangeAtIndex:1]];
                    if(found.length){NSString *resolved=[NSString stringWithFormat:@"v%@ · 脚本声明",found];[versionCache setObject:resolved forKey:cacheKey];return resolved;}
                }
            }
        }
        NSString *fallbackVer=[service[@"builtin"] boolValue]?@"内置同步":@"1.0 · 脚本内联";
        [versionCache setObject:fallbackVer forKey:cacheKey];
        return fallbackVer;
    }
    return [service[@"builtin"] boolValue]?@"内置同步":@"1.0 · 脚本内联";
}
@interface ServiceProbeRedirectGuard : NSObject <NSURLSessionTaskDelegate>
@end
@implementation ServiceProbeRedirectGuard
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    completionHandler(nil);
}
@end
@interface ServiceDetailViewController : UITableViewController
@property(nonatomic, copy) NSDictionary *service;
@property(nonatomic, copy) void (^onToggle)(NSDictionary *, BOOL);
@property(nonatomic, copy) void (^onChangeService)(NSDictionary *, BOOL, void (^)(NSError * _Nullable));
@property(nonatomic) BOOL changingService;
@property(nonatomic) BOOL changingServiceTarget;
@property(nonatomic, copy) void (^onRestart)(NSDictionary *, void (^)(NSError * _Nullable));
@property(nonatomic, copy) void (^onApplyService)(NSDictionary *, NSDictionary *, void (^)(NSError * _Nullable));
@property(nonatomic, copy) void (^onLog)(NSDictionary * _Nullable service);
@property(nonatomic, copy) void (^onSubscribe)(NSString *);
@property(nonatomic, copy) void (^onOpenResource)(NSDictionary *);
@property(nonatomic, copy) void (^onBrowseService)(NSDictionary *);
@property(nonatomic, copy) NSString *health;
@property(nonatomic, strong) NSURLSessionDataTask *probeTask;
@property(nonatomic,strong) NSURLSession *probeSession;
@property(nonatomic, assign) BOOL probing;
@property(nonatomic, assign) BOOL displayedRunning;
@property(nonatomic, copy) NSString *displayedRuntimeStatus;
@property(nonatomic, assign) NSUInteger probeGeneration;
@property(nonatomic,strong) NSDate *lastProbeResponseAt;
@property(nonatomic,assign) BOOL probePlaylistChecked;
@property(nonatomic,assign) NSUInteger probeChannelCount;
@property(nonatomic, copy, nullable) NSNumber *stopPortState; // 0 端口已释放，1 仍可访问，-1 未知
@property(nonatomic, assign) NSUInteger stopVerifyGeneration;
@property(nonatomic, assign) NSUInteger restartGeneration;
@property(nonatomic, assign) NSUInteger changeServiceGeneration;
@property(nonatomic, copy, nullable) NSString *currentRunStartedAt;
@property(nonatomic, strong, nullable) UIView *detailHeroHeaderView;
- (void)reloadThemeAppearance;
- (void)openCodeViewer;
- (void)runtimeStateDidChange;
-  (NSString *)currentRuntimeStatus;
-  (BOOL)running;
-  (void)probe;
-  (void)performServiceChange:(BOOL)enabled;
-  (void)refreshCurrentRunStart;
-  (void)probeIfStale;
-  (void)verifyPortReleasedAfterStop;
@end
@implementation ServiceDetailViewController
- (BOOL)opensMedia {return [ServiceStore isVODMediaService:self.service];}
- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}
- (NSString *)effectiveRuntimeStatusTitle {
    NSString *raw=[self currentRuntimeStatus];
    if(raw.length)return raw;
    if([PyHost isStartingServiceIdentifier:self.service[@"id"]])return @"正在启动运行时会话…";
    if([PyHost hasUncertainSessionForServiceIdentifier:self.service[@"id"]])return @"会话状态待确认 · 可停止清理";
    return [self running]?@"运行时会话活跃 · 本机监听中":@"服务已停止";
}
- (void)setupServiceDetailHeaderView {
    if(!self.isViewLoaded||!self.tableView)return;
    CGFloat width=CGRectGetWidth(self.tableView.bounds)>0?CGRectGetWidth(self.tableView.bounds):390.0;
    UIView *header=[[UIView alloc] initWithFrame:CGRectMake(0,0,width,126)];
    header.backgroundColor=UIColor.clearColor;
    UIView *card=[[UIView alloc] initWithFrame:CGRectZero];
    card.translatesAutoresizingMaskIntoConstraints=NO;
    card.accessibilityIdentifier=@"service.detail.hero.card";
    HostStyleGlassCard(card,18);
    BOOL running=[self running];
    if(running){card.layer.borderWidth=1.0;HostSetLayerBorderColor(card,[HostAccent() colorWithAlphaComponent:0.45]);}
    [header addSubview:card];
    UIView *iconBox=[[UIView alloc] initWithFrame:CGRectZero];
    iconBox.translatesAutoresizingMaskIntoConstraints=NO;
    iconBox.backgroundColor=[HostAccent() colorWithAlphaComponent:0.14];
    HostApplyContinuousCorners(iconBox, 13.0);
    iconBox.layer.cornerCurve=kCACornerCurveContinuous;
    iconBox.layer.borderWidth=0.7;
    HostSetLayerBorderColor(iconBox,[HostAccent() colorWithAlphaComponent:0.32]);
    [card addSubview:iconBox];
    NSString *sym=[self opensMedia]?@"play.tv.fill":([ServiceStore isLiveMediaService:self.service]?@"dot.radiowaves.left.and.right":@"terminal.fill");
    UIImageView *iconView=[[UIImageView alloc] initWithImage:[UIImage systemImageNamed:sym withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:19 weight:UIImageSymbolWeightSemibold]]];
    iconView.translatesAutoresizingMaskIntoConstraints=NO;
    iconView.tintColor=HostAccent();
    [iconBox addSubview:iconView];

    UILabel *titleLbl=[UILabel new];
    titleLbl.translatesAutoresizingMaskIntoConstraints=NO;
    titleLbl.text=self.service[@"name"]?:@"资源服务";
    titleLbl.font=HostRoundedFont(17.5,UIFontWeightBold,UIFontTextStyleHeadline);
    titleLbl.adjustsFontForContentSizeCategory=YES;
    titleLbl.textColor=HostText();
    [card addSubview:titleLbl];

    UILabel *subLbl=[UILabel new];
    subLbl.translatesAutoresizingMaskIntoConstraints=NO;
    subLbl.text=[NSString stringWithFormat:@"%@ · %@ · 端口 %@",ServiceEngineName(self.service),ServiceProtocolName(self.service),self.service[@"port"]?:@8767];
    subLbl.font=HostMonospacedDigitFont(11.5,UIFontWeightMedium,UIFontTextStyleCaption1);
    subLbl.adjustsFontForContentSizeCategory=YES;
    subLbl.textColor=HostSecondaryText();
    subLbl.lineBreakMode=NSLineBreakByTruncatingTail;
    [card addSubview:subLbl];

    UILabel *statusBadge=[UILabel new];
    statusBadge.translatesAutoresizingMaskIntoConstraints=NO;
    statusBadge.text=running?@"  ● 运行中  ":@"  ○ 已停止  ";
    statusBadge.font=HostRoundedFont(11.0,UIFontWeightBold,UIFontTextStyleCaption2);
    statusBadge.adjustsFontForContentSizeCategory=YES;
    statusBadge.textColor=running?UIColor.systemGreenColor:HostSecondaryText();
    statusBadge.backgroundColor=running?[UIColor.systemGreenColor colorWithAlphaComponent:0.15]:[HostText() colorWithAlphaComponent:0.06];
    HostApplyContinuousCorners(statusBadge, kHostRadiusBadge);
    statusBadge.layer.cornerCurve=kCACornerCurveContinuous;
    statusBadge.clipsToBounds=YES;
    [card addSubview:statusBadge];

    UIStackView *actionsStack=[UIStackView new];
    actionsStack.translatesAutoresizingMaskIntoConstraints=NO;
    actionsStack.axis=UILayoutConstraintAxisHorizontal;
    actionsStack.spacing=8;
    actionsStack.distribution=UIStackViewDistributionFillEqually;
    [card addSubview:actionsStack];

    NSArray<NSDictionary *> *btnSpecs=@[
        @{@"title":@"检测接口",@"icon":@"waveform.path.ecg",@"tag":@1,@"hint":@"探测本机端口健康或频道清单"},
        @{@"title":@"查看代码",@"icon":@"chevron.left.forwardslash.chevron.right",@"tag":@2,@"hint":@"在内置阅读器中查看或编辑脚本源码"},
        @{@"title":@"运行日志",@"icon":@"doc.text",@"tag":@3,@"hint":@"打开此服务的运行日志"}
    ];
    for(NSDictionary *spec in btnSpecs){
        UIButton *btn=[UIButton buttonWithType:UIButtonTypeSystem];
        btn.tag=[spec[@"tag"] integerValue];
        UIImage *img=[UIImage systemImageNamed:spec[@"icon"] withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:11.5 weight:UIImageSymbolWeightSemibold]];
        [btn setImage:img forState:UIControlStateNormal];
        [btn setTitle:[NSString stringWithFormat:@" %@",spec[@"title"]] forState:UIControlStateNormal];
        btn.titleLabel.font=HostRoundedFont(12.0,UIFontWeightSemibold,UIFontTextStyleCaption1);
        btn.titleLabel.adjustsFontForContentSizeCategory=YES;
        btn.tintColor=HostAccent();
        [btn setTitleColor:HostText() forState:UIControlStateNormal];
        btn.backgroundColor=[HostText() colorWithAlphaComponent:0.05];
        HostApplyContinuousCorners(btn, kHostRadiusChip);HostInstallPressFeedback(btn);
        btn.layer.cornerCurve=kCACornerCurveContinuous;
        btn.layer.borderWidth=0.5;
        HostSetLayerBorderColor(btn,HostBorder());
        HostInstallPressFeedback(btn);
        btn.accessibilityLabel=spec[@"title"];
        btn.accessibilityHint=spec[@"hint"];
        btn.accessibilityTraits=UIAccessibilityTraitButton;
        [btn addTarget:self action:@selector(handleHeroQuickAction:) forControlEvents:UIControlEventTouchUpInside];
        [actionsStack addArrangedSubview:btn];
    }

    [NSLayoutConstraint activateConstraints:@[
        [card.topAnchor constraintEqualToAnchor:header.topAnchor constant:8],
        [card.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:16],
        [card.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-16],
        [card.bottomAnchor constraintEqualToAnchor:header.bottomAnchor constant:-6],

        [iconBox.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [iconBox.topAnchor constraintEqualToAnchor:card.topAnchor constant:14],
        [iconBox.widthAnchor constraintEqualToConstant:42],
        [iconBox.heightAnchor constraintEqualToConstant:42],

        [iconView.centerXAnchor constraintEqualToAnchor:iconBox.centerXAnchor],
        [iconView.centerYAnchor constraintEqualToAnchor:iconBox.centerYAnchor],

        [statusBadge.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
        [statusBadge.centerYAnchor constraintEqualToAnchor:titleLbl.centerYAnchor],
        [statusBadge.heightAnchor constraintEqualToConstant:20],

        [titleLbl.leadingAnchor constraintEqualToAnchor:iconBox.trailingAnchor constant:12],
        [titleLbl.topAnchor constraintEqualToAnchor:card.topAnchor constant:14],
        [titleLbl.trailingAnchor constraintLessThanOrEqualToAnchor:statusBadge.leadingAnchor constant:-8],

        [subLbl.leadingAnchor constraintEqualToAnchor:titleLbl.leadingAnchor],
        [subLbl.topAnchor constraintEqualToAnchor:titleLbl.bottomAnchor constant:3],
        [subLbl.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],

        [actionsStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [actionsStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
        [actionsStack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12],
        [actionsStack.heightAnchor constraintEqualToConstant:32]
    ]];
    self.detailHeroHeaderView=header;
    self.tableView.tableHeaderView=header;
}
- (void)handleHeroQuickAction:(UIButton *)sender {
    if(sender.tag==1)[self probe];
    else if(sender.tag==2)[self openCodeViewer];
    else if(sender.tag==3 && self.onLog)self.onLog(self.service);
}
- (void)openCodeViewer {
    NSString *codePath = [ServiceStore codePath:self.service];
    NSString *factoryPath = [ServiceStore bundledFactoryCodePathForService:self.service];
    ServiceCodeViewController *v = [ServiceCodeViewController new];
    v.path = codePath;
    v.bundledResourcePath = factoryPath;
    v.readOnly = [self.service[@"builtin"] boolValue];
    __weak typeof(self) weakSelf = self;
    v.onSaveCode = ^{
        ServiceDetailViewController *owner = weakSelf;
        if (!owner) return;
        NSMutableDictionary *updated = [owner.service mutableCopy];
        NSData *factoryData = factoryPath.length ? [NSData dataWithContentsOfFile:factoryPath] : nil;
        NSData *currentData = codePath.length ? [NSData dataWithContentsOfFile:codePath] : nil;
        if (factoryData.length && [currentData isEqualToData:factoryData]) {
            [updated removeObjectForKey:@"userEditedCode"];
        } else {
            updated[@"userEditedCode"] = @YES;
        }
        updated[@"updated"] = @(NSDate.date.timeIntervalSince1970);
        [ServiceStore save:updated];
        owner.service = updated;
        [owner.tableView reloadData];
    };
    [self.navigationController pushViewController:v animated:YES];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = HostSelectedInterfaceStyle();
    self.title = self.service[@"name"];
    self.tableView.backgroundColor = HostBackground();
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 60;
    UIRefreshControl *detailRC = [UIRefreshControl new];
    detailRC.tintColor = HostAccent();
    [detailRC addTarget:self action:@selector(pullRefreshServiceDetail:) forControlEvents:UIControlEventValueChanged];
    self.refreshControl = detailRC;
    self.navigationItem.rightBarButtonItems=nil;
    [self setupServiceDetailHeaderView];
}
- (void)pullRefreshServiceDetail:(UIRefreshControl *)sender {
    [self runtimeStateDidChange];
    if([self running])[self probe];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,300*NSEC_PER_MSEC),dispatch_get_main_queue(),^{[sender endRefreshing];});
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    HostSizeTableHeaderToFit(self.tableView, 126.0);
}
- (void)reloadThemeAppearance {
    if(!self.isViewLoaded)return;
    self.overrideUserInterfaceStyle=HostSelectedInterfaceStyle();
    self.view.overrideUserInterfaceStyle=HostSelectedInterfaceStyle();
    self.tableView.backgroundColor=HostBackground();
    [self setupServiceDetailHeaderView];
    [self.tableView reloadData];
}
- (BOOL)running {
    return [PyHost isRunningServiceIdentifier:self.service[@"id"]];
}
- (NSString *)baseURL {
    return [NSString stringWithFormat:@"http://127.0.0.1:%@", self.service[@"port"] ?: @8767];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    for (NSDictionary *s in [ServiceStore services])
        if ([s[@"id"] isEqualToString:self.service[@"id"]])
            self.service = s;
    self.title = self.service[@"name"];
    NSDictionary *healthSnapshot=[ServiceStore healthSnapshotForServiceIdentifier:self.service[@"id"]];self.health=ServiceHealthDisplay(healthSnapshot);NSTimeInterval checked=[healthSnapshot[@"checkedAt"] doubleValue];self.lastProbeResponseAt=checked>0?[NSDate dateWithTimeIntervalSince1970:checked]:nil;self.probePlaylistChecked=[ServiceStore playlistPathForService:self.service].length>0&&[healthSnapshot[@"channelCount"] respondsToSelector:@selector(unsignedIntegerValue)];self.probeChannelCount=self.probePlaylistChecked?[healthSnapshot[@"channelCount"] unsignedIntegerValue]:0;
    [self setupServiceDetailHeaderView];
    [self.tableView reloadData];
    self.displayedRunning=[self running];
    self.displayedRuntimeStatus=[self currentRuntimeStatus];
    self.stopPortState=nil;
    [self refreshCurrentRunStart];
    // 打开详情即自动检测一次接口健康：运行中才探测，60 秒内已有成功
    // 响应时不再重复探测，避免来回进出页面反复打接口。
    if([self running])[self probeIfStale];
    [NSNotificationCenter.defaultCenter removeObserver:self name:PyHostRuntimeStateDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter removeObserver:self name:ProfileStoreMetadataDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(runtimeStateDidChange) name:PyHostRuntimeStateDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(subscriptionMetadataDidChange) name:ProfileStoreMetadataDidChangeNotification object:nil];
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [NSNotificationCenter.defaultCenter removeObserver:self name:PyHostRuntimeStateDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter removeObserver:self name:ProfileStoreMetadataDidChangeNotification object:nil];
    self.probeGeneration++;
    self.stopVerifyGeneration++;
    [self.probeTask cancel];
    self.probeTask=nil;
    [self.probeSession invalidateAndCancel];self.probeSession=nil;
    self.probing = NO;
}
- (void)dealloc {[NSNotificationCenter.defaultCenter removeObserver:self];[self.probeTask cancel];[self.probeSession invalidateAndCancel];}
- (NSString *)currentRuntimeStatus {return [PyHost runtimeStatusDescriptionForServiceIdentifier:self.service[@"id"]];}
- (void)subscriptionMetadataDidChange {if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(),^{[self subscriptionMetadataDidChange];});return;}if(self.isViewLoaded&&self.view.window)[self.tableView reloadSections:[NSIndexSet indexSetWithIndex:2] withRowAnimation:UITableViewRowAnimationNone];}
- (void)runtimeStateDidChange {
    if(!NSThread.isMainThread){__weak typeof(self) weakSelf=self;dispatch_async(dispatch_get_main_queue(),^{[weakSelf runtimeStateDidChange];});return;}
    if(!self.isViewLoaded)return;
    BOOL wasRunning=self.displayedRunning;
    BOOL running=[self running];NSString *status=[self currentRuntimeStatus];
    BOOL changed=running!=self.displayedRunning||![status isEqualToString:self.displayedRuntimeStatus];
    self.displayedRunning=running;self.displayedRuntimeStatus=status;
    if(changed){[self setupServiceDetailHeaderView];[self.tableView reloadSections:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0,2)] withRowAnimation:UITableViewRowAnimationNone];[self refreshCurrentRunStart];}
    if(!wasRunning&&running)self.stopPortState=nil;
    // 运行 → 已停止：停止只代表会话结束，不代表监听端口已释放。
    // 后台确认一次端口状态，让“已停止”有实测依据；结果只改文案。
    if(wasRunning&&!running)[self verifyPortReleasedAfterStop];
    if(!running&&self.probing){self.probeGeneration++;[self.probeTask cancel];self.probeTask=nil;[self.probeSession invalidateAndCancel];self.probeSession=nil;self.probing=NO;self.health=@"服务已停止 · 未完成检测";[self.tableView reloadSections:[NSIndexSet indexSetWithIndex:1] withRowAnimation:UITableViewRowAnimationNone];}
}
- (void)probeIfStale {
    if(self.probing)return;
    if(self.lastProbeResponseAt&&-[self.lastProbeResponseAt timeIntervalSinceNow]<60)return;
    [self probe];
}
- (void)verifyPortReleasedAfterStop {
    NSInteger port=[self.service[@"port"] integerValue];
    if(port<1||port>65535)return;
    NSUInteger generation=++self.stopVerifyGeneration;
    __weak typeof(self) w=self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
        int state=HostLocalPortState((int)port);
        dispatch_async(dispatch_get_main_queue(),^{ServiceDetailViewController *owner=w;if(!owner||generation!=owner.stopVerifyGeneration||[owner running])return;owner.stopPortState=@(state);[owner.tableView reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:UITableViewRowAnimationNone];});
    });
}
- (NSString *)stopDetailText {
    if(!self.stopPortState)return @"已停止 · 点按开关启动服务";
    if([self.stopPortState integerValue]==0)return @"已停止 · 本机端口已释放";
    if([self.stopPortState integerValue]==1)return @"已停止 · 端口仍可访问，请检查是否有其他程序占用";
    return @"已停止 · 端口状态未知";
}
- (void)refreshCurrentRunStart {
    if(![self running]){
        if(self.currentRunStartedAt){self.currentRunStartedAt=nil;if(self.isViewLoaded&&self.view.window)[self.tableView reloadSections:[NSIndexSet indexSetWithIndex:2] withRowAnimation:UITableViewRowAnimationNone];}
        return;
    }
    NSString *identifier=[self.service[@"id"] isKindOfClass:NSString.class]?self.service[@"id"]:@"";
    if(!identifier.length)return;
    __weak typeof(self) weakSelf=self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
        NSString *value=nil;
        NSArray<NSDictionary *> *runs=[PluginLogStore.shared runsForIdentifier:identifier];
        for(NSDictionary *record in runs){
            if([record[@"legacy"] boolValue])continue;
            NSTimeInterval started=[record[@"startedAt"] doubleValue];
            if(started>0){value=ServiceFormatDateWithPattern([NSDate dateWithTimeIntervalSince1970:started],@"yyyy-MM-dd HH:mm");break;}
        }
        dispatch_async(dispatch_get_main_queue(),^{
            ServiceDetailViewController *owner=weakSelf;if(!owner||![owner running])return;
            if((value&&![value isEqualToString:owner.currentRunStartedAt])||(!value&&owner.currentRunStartedAt)){owner.currentRunStartedAt=value;if(owner.isViewLoaded&&owner.view.window)[owner.tableView reloadSections:[NSIndexSet indexSetWithIndex:2] withRowAnimation:UITableViewRowAnimationNone];}
        });
    });
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 5;
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 2 && [ServiceStore subscriptionURLForService:self.service].length > 0) return 13;
    return section == 0   ? 2
           : section == 1 ? 3
           : section == 2 ? ([ServiceStore isLiveMediaService:self.service]?13:7)
           : section == 3 ? 5
                          : ([self.service[@"builtin"] boolValue] ? 0 : 1);
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    NSArray<NSString *> *titles = @[
        [NSString stringWithFormat:@"%@ · 服务状态", ServiceEngineName(self.service)],
        @"本机访问", @"服务信息", @"运行与使用"
    ];
    return section >= 0 && section < (NSInteger)titles.count ? titles[(NSUInteger)section] : nil;
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0)
        return [@[ @"每个服务可独立启停。运行时活跃不代表 HTTP 健康或视频已完成解码；可在服务详情中分别检测接口。", self.service[@"manifest"][@"compatibilityNote"]?:@"" ] componentsJoinedByString:@"\n"];
    return nil;
}
- (void)tableView:(UITableView *)tableView willDisplayHeaderView:(UIView *)view forSection:(NSInteger)section { HostStyleSectionHeaderView(view); }
- (void)tableView:(UITableView *)tableView willDisplayFooterView:(UIView *)view forSection:(NSInteger)section { HostStyleSectionFooterView(view); }
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)ip {
    BOOL subtitleLayout=(ip.section==0&&ip.row==0)||(ip.section==1&&(ip.row==0||ip.row==2))||(ip.section==2&&(ip.row==6||ip.row==7||ip.row==8||ip.row==9));
    BOOL addressRow=ip.section==2&&(ip.row==6||ip.row==7||ip.row==8);
    NSString *reuse=subtitleLayout?(addressRow?@"service.detail.address":@"service.detail.subtitle"):@"service.detail.row";
    UITableViewCell *c = [tableView dequeueReusableCellWithIdentifier:reuse];
    if(!c)c=[[UITableViewCell alloc] initWithStyle:subtitleLayout?UITableViewCellStyleSubtitle:UITableViewCellStyleValue1 reuseIdentifier:reuse];
    c.backgroundColor = HostCard();
    c.layer.cornerRadius = 14;
    c.layer.cornerCurve = kCACornerCurveContinuous;
    c.clipsToBounds = YES;
    c.layer.borderWidth = 0.6;
    HostSetLayerBorderColor(c, HostBorder());
    c.textLabel.textColor = HostText();
    c.detailTextLabel.textColor = HostSecondaryText();
    c.textLabel.font = HostRoundedFont(15.0,UIFontWeightMedium,UIFontTextStyleSubheadline);
    c.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    c.textLabel.adjustsFontForContentSizeCategory=YES;
    c.detailTextLabel.adjustsFontForContentSizeCategory=YES;
    c.textLabel.numberOfLines = subtitleLayout ? 2 : 1;
    c.detailTextLabel.numberOfLines = 0;
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    c.accessoryView=nil;c.accessoryType=UITableViewCellAccessoryNone;c.imageView.image=nil;c.textLabel.attributedText=nil;c.detailTextLabel.attributedText=nil;c.detailTextLabel.text=@"";c.textLabel.textAlignment=NSTextAlignmentNatural;c.detailTextLabel.textAlignment=NSTextAlignmentNatural;
    if (ip.section == 0) {
        if (ip.row == 0) {
            BOOL isRunning = [self running];
            c.textLabel.text = [self effectiveRuntimeStatusTitle];
            c.textLabel.font = HostRoundedFont(15.5,UIFontWeightSemibold,UIFontTextStyleSubheadline);
            c.textLabel.textColor = isRunning ? UIColor.systemGreenColor : HostText();
            c.detailTextLabel.text = isRunning ? (self.health.length ? self.health : @"HTTP 健康状态未知 · 点按“检测服务接口”") : [self stopDetailText];
            c.imageView.image = [UIImage systemImageNamed:isRunning ? @"bolt.horizontal.circle.fill" : @"power.circle.fill"];
            c.imageView.tintColor = isRunning ? UIColor.systemGreenColor : HostSecondaryText();
            UIButton *control=[UIButton buttonWithType:UIButtonTypeSystem];
            BOOL managed=[PyHost isManagedServiceIdentifier:self.service[@"id"]];
            BOOL starting=[PyHost isStartingServiceIdentifier:self.service[@"id"]],uncertain=[PyHost hasUncertainSessionForServiceIdentifier:self.service[@"id"]];
            NSString *controlTitle=self.changingService?(self.changingServiceTarget?@"正在启动…":@"正在停止…"):(starting?@"启动中…":(uncertain?@"停止并清理":(managed?@"停止":@"启动")));
            [control setTitle:controlTitle forState:UIControlStateNormal];
            control.titleLabel.font=HostRoundedFont(13.0,UIFontWeightSemibold,UIFontTextStyleCaption1);control.frame=CGRectMake(0,0,98,38);control.enabled=!self.changingService&&!starting;
            control.backgroundColor=managed?HostNeutralSurface():HostSelectedSurface();
            control.tintColor=managed?HostText():HostAccent();
            control.layer.cornerRadius=12;control.layer.cornerCurve=kCACornerCurveContinuous;control.layer.borderWidth=0.6;
            HostSetLayerBorderColor(control,managed?HostBorder():[HostAccent() colorWithAlphaComponent:0.35]);
            HostInstallPressFeedback(control);
            control.accessibilityLabel=self.changingService?(self.changingServiceTarget?@"正在启动服务":@"正在停止服务"):(starting?@"服务启动中":(uncertain?@"停止并清理不确定会话":(managed?@"停止服务":@"启动服务")));
            control.accessibilityHint=managed?@"停止此资源服务":@"启动此资源服务";
            control.accessibilityTraits=UIAccessibilityTraitButton;
            control.accessibilityValue=isRunning?@"运行中":@"已停止";
            [control addTarget:self action:@selector(changeService:) forControlEvents:UIControlEventTouchUpInside];c.accessoryView=control;
        } else {
            c.textLabel.text = @"允许局域网访问";
            c.detailTextLabel.text = [self.service[@"lan"] boolValue] ? @"已开启" : @"仅本机";
            c.imageView.image = [UIImage systemImageNamed:@"network"];
            c.imageView.tintColor = HostAccent();
            // 只读展示会让人误以为点按可改：给出去编辑器的入口。
            c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            c.selectionStyle = UITableViewCellSelectionStyleDefault;
        }
    } else if (ip.section == 1) {
        NSString *playlistPath=[ServiceStore playlistPathForService:self.service];
        NSString *probePath=[ServiceStore isMediaService:self.service]?@"/health":([self.service[@"builtin"] boolValue]?@"/all.m3u":(playlistPath?:@"/"));
        c.textLabel.text = @[ @"本机端口", @"复制访问地址", @"检测服务接口" ][ip.row];
        c.imageView.image = [UIImage systemImageNamed:@[ @"point.3.connected.trianglepath.dotted", @"link", @"waveform.path.ecg" ][ip.row]];
        c.imageView.tintColor = HostAccent();
        c.detailTextLabel.text = ip.row == 0   ? [ServiceStore portRecognitionSummaryForService:self.service]
                                 : ip.row == 1 ? [self baseURL]
                                               : (self.health ?: [NSString stringWithFormat:@"GET %@ · 点击检测",probePath]);
        if (ip.row > 0) {
            c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            c.selectionStyle = UITableViewCellSelectionStyleDefault;
        }
    } else if (ip.section == 2) {
        c.textLabel.text = @[ @"运行引擎", @"资源协议识别", @"版本", @"代码来源", @"入口文件", @"上次更新", @"源地址", @"服务订阅地址", @"节目单地址", @"订阅清单状态", @"频道数量", @"最近成功刷新", @"本次启动时间" ][ip.row];
        NSArray<NSString *> *infoIcons = @[ @"cpu", @"puzzlepiece.extension", @"tag", @"icloud.and.arrow.down", @"doc.text.fill", @"clock.arrow.circlepath", @"link.circle", @"dot.radiowaves.left.and.right", @"calendar.badge.clock", @"checkmark.shield", @"tv", @"arrow.clockwise.circle", @"play.circle" ];
        if (ip.row < (NSInteger)infoIcons.count) {
            c.imageView.image = [UIImage systemImageNamed:infoIcons[(NSUInteger)ip.row]];
            c.imageView.tintColor = HostSecondaryText();
        }
        NSDate *updated = [NSDate dateWithTimeIntervalSince1970:[self.service[@"updated"] doubleValue]];
        NSString *version = ServiceResolvedVersionText(self.service);
        NSString *playlistURL=[ServiceStore subscriptionURLForService:self.service];NSDictionary *playlistMetadata=playlistURL.length?[ProfileStore metadata:playlistURL]:@{};NSArray *cachedChannels=[playlistMetadata[@"cachedChannels"] isKindOfClass:NSArray.class]?playlistMetadata[@"cachedChannels"]:@[];
        NSString *playlistStatus=[playlistMetadata[@"status"] isKindOfClass:NSString.class]?playlistMetadata[@"status"]:(playlistURL.length?([self running]?@"等待读取订阅清单":@"服务已停止 · 保留最近频道"):@"未配置播放列表路径");
        NSString *lastRefresh=[playlistMetadata[@"updatedAt"] doubleValue]>0?ServiceFormatDateWithPattern([NSDate dateWithTimeIntervalSince1970:[playlistMetadata[@"updatedAt"] doubleValue]],@"yyyy-MM-dd HH:mm"):@"尚无成功记录";
        NSString *sourceURL=[self.service[@"url"] length]?self.service[@"url"]:@"随应用提供";
        NSString *epgURL=[ServiceStore epgURLForService:self.service];
        NSString *codeName=[ServiceStore codePath:self.service].lastPathComponent;
        NSArray *values = @[
            ServiceEngineName(self.service),
            ServiceProtocolName(self.service),
            version,
            [self.service[@"builtin"] boolValue]
                ? @"内置"
                : ([self.service[@"url"] length] ? @"远程链接" : @"本地文件 / 代码"),
            codeName.length ? codeName : @"—",
            [self.service[@"updated"] doubleValue] > 0 ? ServiceFormatDateWithPattern(updated,@"yyyy-MM-dd HH:mm") : @"随应用更新",
            sourceURL,
            playlistURL.length ? playlistURL : @"未声明或未识别播放列表路径",
            epgURL.length ? epgURL : @"尚未从订阅清单中识别",
            playlistStatus,
            cachedChannels.count? [NSString stringWithFormat:@"%lu 个缓存频道",(unsigned long)cachedChannels.count]:(self.probePlaylistChecked?[NSString stringWithFormat:@"%ld 个 · 接口探测",(long)self.probeChannelCount]:@"未知 · 尚未读取有效清单"),
            lastRefresh,
            self.currentRunStartedAt?:([self running]?@"未知 · 无运行记录":@"未运行")
        ];
        c.detailTextLabel.text = values[ip.row];
        if (ip.row == 4 && codeName.length) {
            c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            c.selectionStyle = UITableViewCellSelectionStyleDefault;
        }
        NSString *address=ip.row==6?values[6]:(ip.row==7?values[7]:(ip.row==8?values[8]:nil));
        if(address){c.detailTextLabel.textAlignment=NSTextAlignmentLeft;if([address hasPrefix:@"http://"]||[address.lowercaseString hasPrefix:@"https://"]){c.accessoryType=UITableViewCellAccessoryDisclosureIndicator;c.selectionStyle=UITableViewCellSelectionStyleDefault;}}
    } else if (ip.section == 3) {
        c.textLabel.text = @[ @"查看日志", @"打开资源详情与配置", @"查看 / 导出代码", @"添加到直播订阅", @"重启服务" ][ip.row];
        if(ip.row==3){if([self opensMedia])c.textLabel.text=@"打开影视";else if([ServiceStore subscriptionURLForService:self.service].length)c.textLabel.text=@"打开直播频道";else c.textLabel.text=@"配置直播列表路径";}
        if(ip.row==4){c.detailTextLabel.text=[self running]?@"先停止再启动，端口不变":@"服务未运行 · 请先启动";c.textLabel.textColor=[self running]?HostText():HostSecondaryText();}
        c.imageView.image = [UIImage systemImageNamed:@[
            @"doc.text", @"square.and.pencil", @"square.and.arrow.up", @"plus.rectangle.on.rectangle", @"arrow.triangle.2.circlepath"
        ][ip.row]];
        c.imageView.tintColor = HostAccent();
        c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
        c.textLabel.text = @"删除服务";
        c.textLabel.textColor = UIColor.systemRedColor;
    }
    // VoiceOver：可点按的行补按钮特征与提示，纯展示行保持静态文本特征。
    if(c.selectionStyle==UITableViewCellSelectionStyleDefault){
        c.accessibilityTraits=UIAccessibilityTraitButton;
        if(!c.accessibilityHint.length)c.accessibilityHint=@"点按执行此行操作";
    }else{
        c.accessibilityTraits=UIAccessibilityTraitStaticText;
    }
    c.imageView.accessibilityElementsHidden=YES;
    return c;
}
- (void)changeService:(UIButton *)sender {
    if(self.changingService)return;BOOL uncertain=[PyHost hasUncertainSessionForServiceIdentifier:self.service[@"id"]];[self performServiceChange:uncertain?NO:![PyHost isManagedServiceIdentifier:self.service[@"id"]]];
}
- (void)performServiceChange:(BOOL)enabled {
    if(!self.onChangeService){if(self.onToggle)self.onToggle(self.service,enabled);return;}
    self.changingService=YES;self.changingServiceTarget=enabled;NSUInteger changeGen=++self.changeServiceGeneration;[self.tableView reloadData];__weak typeof(self) weakSelf=self;NSDictionary *service=self.service;
    self.onChangeService(service,enabled,^(NSError *error){dispatch_async(dispatch_get_main_queue(),^{
        ServiceDetailViewController *owner=weakSelf;if(!owner||changeGen!=owner.changeServiceGeneration)return;owner.changingService=NO;[owner.tableView reloadData];
        if(error){UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"服务操作失败" message:error.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
            if(owner.onChangeService)[alert addAction:[UIAlertAction actionWithTitle:@"重试" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action){[owner performServiceChange:enabled];}]];
            if(owner.onLog)[alert addAction:[UIAlertAction actionWithTitle:@"查看日志" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action){owner.onLog(service);}]];
            [alert addAction:[UIAlertAction actionWithTitle:@"完成" style:UIAlertActionStyleCancel handler:nil]];[owner presentViewController:alert animated:YES completion:nil];}
    });});
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,30*NSEC_PER_SEC),dispatch_get_main_queue(),^{
        ServiceDetailViewController *owner=weakSelf;if(!owner||changeGen!=owner.changeServiceGeneration||!owner.changingService)return;
        owner.changingService=NO;[owner.tableView reloadData];
        UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"服务操作超时" message:@"服务启停响应超时，请查看此服务日志确认状态。" preferredStyle:UIAlertControllerStyleAlert];[alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];[owner presentViewController:alert animated:YES completion:nil];
    });
}
- (void)toggle:(UISwitch *)sender {
    if (self.onToggle)
        self.onToggle(self.service, sender.on);
    [self.tableView reloadData];
}
- (void)edit {
    if(self.onOpenResource){self.onOpenResource(self.service);return;}
    ServiceEditorViewController *v = [ServiceEditorViewController new];
    v.service = self.service;
    v.onApplyService = self.onApplyService;
    [self.navigationController pushViewController:v animated:YES];
}
- (void)probe {
    if (self.probing)
        return;
    if(![self running]){self.health=@"服务未运行 · 未检测";[self.tableView reloadSections:[NSIndexSet indexSetWithIndex:1] withRowAnimation:UITableViewRowAnimationNone];return;}
    self.probing = YES;
    self.health = @"检测中…";
    self.probePlaylistChecked=NO;self.probeChannelCount=0;
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:1] withRowAnimation:UITableViewRowAnimationNone];
    BOOL manifestService=[ServiceStore isMediaService:self.service];
    NSString *playlistPath=[ServiceStore playlistPathForService:self.service];
    NSString *path=manifestService?@"/health":(playlistPath?:@"/");
    NSURL *probeURL=[NSURL URLWithString:[[self baseURL] stringByAppendingString:path]];
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:probeURL];
    NSString *probeHost=[[probeURL.host lowercaseString] stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"[]"]]?:@"";
    if([@[@"127.0.0.1",@"localhost",@"::1"] containsObject:probeHost]){NSString *tok=PyHostControlToken();if(tok.length)[r setValue:tok forHTTPHeaderField:@"X-CCTVHost-Token"];}
    r.timeoutInterval = 5;
    r.cachePolicy=NSURLRequestReloadIgnoringLocalCacheData;
    NSUInteger generation=++self.probeGeneration;
    __weak typeof(self) w = self;
    [self.probeTask cancel];self.probeTask=nil;
    [self.probeSession invalidateAndCancel];self.probeSession=nil;
    NSURLSessionConfiguration *configuration=NSURLSessionConfiguration.ephemeralSessionConfiguration;configuration.URLCache=nil;configuration.requestCachePolicy=NSURLRequestReloadIgnoringLocalCacheData;
    NSURLSession *createdSession=[NSURLSession sessionWithConfiguration:configuration delegate:[ServiceProbeRedirectGuard new] delegateQueue:nil];
    self.probeSession=createdSession;
    self.probeTask = [createdSession
        dataTaskWithRequest:r
          completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
              [createdSession finishTasksAndInvalidate];
              if(!w||generation!=w.probeGeneration)return;
              w.probing = NO;
              w.probeTask=nil;
              [w.probeSession finishTasksAndInvalidate];w.probeSession=nil;
              NSInteger status=[response isKindOfClass:NSHTTPURLResponse.class]?[(NSHTTPURLResponse *)response statusCode]:0;
              if(!error&&status)w.lastProbeResponseAt=NSDate.date;
              NSString *time=w.lastProbeResponseAt?[NSString stringWithFormat:@" · 最近 HTTP 响应 %@",ServiceFormatDateWithPattern(w.lastProbeResponseAt,@"HH:mm")]:@"";
              if(error)w.health=[NSString stringWithFormat:@"连接失败：%@",error.localizedDescription?:@"未知错误"];
              else if(status<200||status>=300)w.health=[NSString stringWithFormat:@"HTTP 可达 · 返回 %ld · 服务状态未知%@",(long)status,time];
              else if(manifestService){id json=data.length?[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL]:nil;BOOL healthy=[json isKindOfClass:NSDictionary.class]&&[json[@"ok"] isKindOfClass:NSNumber.class]&&[json[@"ok"] boolValue];w.health=[(healthy?@"健康检查通过 · GET /health":@"HTTP 可访问 · /health 未确认健康字段") stringByAppendingString:time];}
              else if(playlistPath.length){NSString *text=data.length<=10*1024*1024?[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]:nil;NSArray *channels=text.length?[M3UParser parse:text baseURL:probeURL]:@[];BOOL format=[text containsString:@"#EXTM3U"]||[text containsString:@"#EXTINF"]||channels.count>0;if(format){w.probePlaylistChecked=YES;w.probeChannelCount=channels.count;NSString *detectedEPG=text.length?[M3UParser epgURL:text baseURL:probeURL]:nil;if(!detectedEPG.length){NSString *epgPath=[ServiceStore epgPathForService:w.service];if(epgPath.length)detectedEPG=[[w baseURL] stringByAppendingString:epgPath];}NSString *subURL=[ServiceStore subscriptionURLForService:w.service];if(subURL.length&&detectedEPG.length){[ProfileStore update:subURL values:@{@"managedServiceID":w.service[@"id"]?:@"",@"detectedEPGURL":detectedEPG}];[NSNotificationCenter.defaultCenter postNotificationName:ProfileStoreMetadataDidChangeNotification object:subURL];}}w.health=[(format?[NSString stringWithFormat:@"频道清单可读取 · %lu 个频道",(unsigned long)channels.count]:[NSString stringWithFormat:@"HTTP %ld · 响应不是有效频道清单",(long)status]) stringByAppendingString:time];}
              else w.health=[[NSString stringWithFormat:@"HTTP 可访问 · GET %@ 返回 %ld · 健康状态未知",path,(long)status] stringByAppendingString:time];
              NSMutableDictionary *snapshot=[@{@"status":error?@"failed":((status>=200&&status<300)?@"reachable":@"http-error"),@"result":w.health?:@"检测完成",@"httpStatus":@(status),@"checkedAt":@(NSDate.date.timeIntervalSince1970),@"path":path?:@"/"} mutableCopy];if(w.probePlaylistChecked)snapshot[@"channelCount"]=@(w.probeChannelCount);[ServiceStore recordHealthSnapshot:snapshot forServiceIdentifier:w.service[@"id"]];
              [w.tableView reloadSections:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0,3)] withRowAnimation:UITableViewRowAnimationNone];
            });
          }];
    [self.probeTask resume];
}
- (void)restart {
    // 重启只对运行中的服务有意义：已停止的服务用第 0 区的开关启动，
    // 避免“重启”被误读成启动。进行中用 prompt 反馈，失败弹明确原因。
    if(self.changingService)return;
    if(![self running]){self.navigationItem.prompt=@"服务未运行 · 请先启动";__weak typeof(self) weakSelf=self;dispatch_after(dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),dispatch_get_main_queue(),^{ServiceDetailViewController *owner=weakSelf;if(owner&&[owner.navigationItem.prompt isEqual:@"服务未运行 · 请先启动"])owner.navigationItem.prompt=nil;});return;}
    if(!self.onRestart){self.navigationItem.prompt=@"当前版本不支持重启此服务";__weak typeof(self) weakSelf=self;dispatch_after(dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),dispatch_get_main_queue(),^{ServiceDetailViewController *owner=weakSelf;if(owner&&[owner.navigationItem.prompt isEqual:@"当前版本不支持重启此服务"])owner.navigationItem.prompt=nil;});return;}
    self.changingService=YES;self.changingServiceTarget=YES;[self.tableView reloadData];
    self.navigationItem.prompt=@"正在重启服务…";__weak typeof(self) w=self;
    NSUInteger restartGen=++self.restartGeneration;
    self.onRestart(self.service,^(NSError *error){
        dispatch_async(dispatch_get_main_queue(),^{
            ServiceDetailViewController *owner=w;if(!owner||restartGen!=owner.restartGeneration)return;
            owner.changingService=NO;owner.navigationItem.prompt=nil;[owner.tableView reloadData];
            if(error){UIAlertController *a=[UIAlertController alertControllerWithTitle:@"重启失败" message:error.localizedDescription preferredStyle:UIAlertControllerStyleAlert];[a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];[owner presentViewController:a animated:YES completion:nil];}
        });
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,30*NSEC_PER_SEC),dispatch_get_main_queue(),^{
        ServiceDetailViewController *owner=w;if(!owner||restartGen!=owner.restartGeneration||!owner.changingService)return;
        owner.changingService=NO;owner.navigationItem.prompt=nil;[owner.tableView reloadData];
        UIAlertController *a=[UIAlertController alertControllerWithTitle:@"重启超时" message:@"服务重启超时，请查看此服务日志确认状态。" preferredStyle:UIAlertControllerStyleAlert];[a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];[owner presentViewController:a animated:YES completion:nil];
    });
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tableView deselectRowAtIndexPath:ip animated:YES];
    if (ip.section == 0 && ip.row == 1) {
        [self edit];
        return;
    }
    if (ip.section == 1 && ip.row == 1) {
        UIPasteboard.generalPasteboard.string = [self baseURL];
        self.navigationItem.prompt = @"地址已复制";
        __weak typeof(self) weakSelf=self;dispatch_after(dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),dispatch_get_main_queue(),^{ServiceDetailViewController *owner=weakSelf;if(owner&&[owner.navigationItem.prompt isEqual:@"地址已复制"])owner.navigationItem.prompt=nil;});
        [tableView reloadData];
    } else if (ip.section == 1 && ip.row == 2)
        [self probe];
    else if(ip.section==2 && ip.row==4) {
        if([ServiceStore codePath:self.service].length)[self openCodeViewer];
    }
    else if(ip.section==2 && (ip.row==6||ip.row==7||ip.row==8)) {
        NSString *value=ip.row==6?([self.service[@"url"] isKindOfClass:NSString.class]?self.service[@"url"]:@""):(ip.row==7?[ServiceStore subscriptionURLForService:self.service]:[ServiceStore epgURLForService:self.service]);
        if(value.length){UIPasteboard.generalPasteboard.string=value;NSString *message=ip.row==6?@"源地址已复制":(ip.row==7?@"服务订阅地址已复制":@"节目单地址已复制");self.navigationItem.prompt=message;__weak typeof(self) weakSelf=self;dispatch_after(dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),dispatch_get_main_queue(),^{ServiceDetailViewController *owner=weakSelf;if(owner&&[owner.navigationItem.prompt isEqual:message])owner.navigationItem.prompt=nil;});}
    }
    else if (ip.section == 3) {
        if (ip.row == 0) {
            if (self.onLog)
                self.onLog(self.service);
        } else if (ip.row == 1)
            [self edit];
        else if (ip.row == 2) {
            __weak typeof(self) weakSelf = self;
            NSArray<HostGlassSheetAction *> *codeActs = @[
                [HostGlassSheetAction actionWithTitle:@"查看代码" subtitle:@"在内置代码阅读器中查看或编辑脚本源码" value:nil icon:@"chevron.left.forwardslash.chevron.right" tint:HostAccent() destructive:NO selected:NO handler:^{
                    ServiceDetailViewController *owner = weakSelf;
                    if (!owner) return;
                    NSString *codePath = [ServiceStore codePath:owner.service];
                    NSString *factoryPath = [ServiceStore bundledFactoryCodePathForService:owner.service];
                    ServiceCodeViewController *v = [ServiceCodeViewController new];
                    v.path = codePath;
                    v.bundledResourcePath = factoryPath;
                    v.readOnly = [owner.service[@"builtin"] boolValue];
                    v.onSaveCode = ^{
                        ServiceDetailViewController *innerOwner = weakSelf;
                        if (!innerOwner) return;
                        NSMutableDictionary *updated = [innerOwner.service mutableCopy];
                        NSData *factoryData = factoryPath.length ? [NSData dataWithContentsOfFile:factoryPath] : nil;
                        NSData *currentData = codePath.length ? [NSData dataWithContentsOfFile:codePath] : nil;
                        if (factoryData.length && [currentData isEqualToData:factoryData]) {
                            [updated removeObjectForKey:@"userEditedCode"];
                        } else {
                            updated[@"userEditedCode"] = @YES;
                        }
                        updated[@"updated"] = @(NSDate.date.timeIntervalSince1970);
                        [ServiceStore save:updated];
                        innerOwner.service = updated;
                        [innerOwner.tableView reloadData];
                    };
                    [owner.navigationController pushViewController:v animated:YES];
                }],
                [HostGlassSheetAction actionWithTitle:@"导出文件" subtitle:@"通过系统分享面板导出脚本或归档包" value:nil icon:@"square.and.arrow.up" tint:UIColor.systemBlueColor destructive:NO selected:NO handler:^{
                    ServiceDetailViewController *owner = weakSelf;
                    if (!owner) return;
                    NSString *exportPath=[owner.service[@"archivePath"] length]?owner.service[@"archivePath"]:[ServiceStore codePath:owner.service];
                    if(!exportPath.length){UIAlertController *notice=[UIAlertController alertControllerWithTitle:@"无法导出" message:@"未找到可导出的资源文件。" preferredStyle:UIAlertControllerStyleAlert];[notice addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];[owner presentViewController:notice animated:YES completion:nil];return;}
                    UIActivityViewController *v = [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:exportPath]] applicationActivities:nil];
                    v.popoverPresentationController.sourceView = owner.view;
                    v.popoverPresentationController.sourceRect = CGRectMake(owner.view.bounds.size.width / 2, owner.view.bounds.size.height / 2, 1, 1);
                    [owner presentViewController:v animated:YES completion:nil];
                }]
            ];
            UITableViewCell *actionCell=[tableView cellForRowAtIndexPath:ip];
            [HostGlassActionSheetViewController presentOn:self
                                                    title:@"资源代码"
                                                 subtitle:(self.service[@"name"] ?: @"脚本文件操作")
                                                badgeText:([self.service[@"builtin"] boolValue] ? @"内置只读" : @"本机脚本")
                                               badgeColor:HostAccent()
                                                 sections:@[[HostGlassSheetSection sectionWithTitle:@"代码操作" actions:codeActs]]
                                               sourceView:(actionCell?:self.view)];
        } else if (ip.row == 3) {
            if([self opensMedia]){if(self.onBrowseService)self.onBrowseService(self.service);return;}
            NSString *u = [ServiceStore subscriptionURLForService:self.service];
            if (self.onSubscribe) {
                if(u.length)self.onSubscribe(u);else{__weak typeof(self) weakSelf=self;UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"未配置直播列表" message:@"请编辑服务，填写或修复播放列表路径后再添加频道。" preferredStyle:UIAlertControllerStyleAlert];[alert addAction:[UIAlertAction actionWithTitle:@"编辑服务" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){[weakSelf edit];}]];[alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];[self presentViewController:alert animated:YES completion:nil];}
            }
        } else if (ip.row == 4) {
            [self restart];
        }
    } else if (ip.section == 4) {
        if ([PyHost isManagedServiceIdentifier:self.service[@"id"]]) {
            // 运行中的服务点“删除”此前静默无反应：明确告诉用户先停止再删。
            UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"请先停止服务" message:@"该服务正在运行、停止或清理中，停止后才能删除本机保存的服务与代码文件。" preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
            return;
        }
        UIAlertController *a =
            [UIAlertController alertControllerWithTitle:@"删除服务？"
                                                message:@"这会删除本机保存的服务与代码文件。"
                                         preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [a addAction:[UIAlertAction actionWithTitle:@"删除"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
                                              [ServiceStore remove:self.service[@"id"]];
                                              [self.navigationController popViewControllerAnimated:YES];
                                            }]];
        [self presentViewController:a animated:YES completion:nil];
    }
}
- (void)tableView:(UITableView *)tableView didHighlightRowAtIndexPath:(NSIndexPath *)ip { UITableViewCell *c=[tableView cellForRowAtIndexPath:ip]; if(!c||UIAccessibilityIsReduceMotionEnabled())return; [UIView animateWithDuration:0.10 delay:0 usingSpringWithDamping:0.8 initialSpringVelocity:0.2 options:UIViewAnimationOptionBeginFromCurrentState|UIViewAnimationOptionAllowUserInteraction animations:^{c.transform=CGAffineTransformMakeScale(0.982,0.982);} completion:nil]; }
- (void)tableView:(UITableView *)tableView didUnhighlightRowAtIndexPath:(NSIndexPath *)ip { UITableViewCell *c=[tableView cellForRowAtIndexPath:ip]; if(!c)return; [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.75 initialSpringVelocity:0.2 options:UIViewAnimationOptionBeginFromCurrentState|UIViewAnimationOptionAllowUserInteraction animations:^{c.transform=CGAffineTransformIdentity;} completion:nil]; }
- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)ip point:(CGPoint)point {
    (void)point;
    UITableViewCell *cell=[tableView cellForRowAtIndexPath:ip];
    NSString *title=cell.textLabel.text?:@"";
    NSString *detail=cell.detailTextLabel.text?:@"";
    if(!title.length&&!detail.length)return nil;
    __weak typeof(self) weakSelf=self;
    return [UIContextMenuConfiguration configurationWithIdentifier:ip previewProvider:nil actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested){
        NSMutableArray<UIMenuElement *> *items=[NSMutableArray array];
        if(detail.length){
            [items addObject:[UIAction actionWithTitle:@"复制此项内容" image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil handler:^(__unused UIAction *a){
                UIPasteboard.generalPasteboard.string=detail;
                weakSelf.navigationItem.prompt=@"已复制到剪贴板";
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),dispatch_get_main_queue(),^{if([weakSelf.navigationItem.prompt isEqual:@"已复制到剪贴板"])weakSelf.navigationItem.prompt=nil;});
            }]];
        }
        [items addObject:[UIAction actionWithTitle:@"复制完整键值" image:[UIImage systemImageNamed:@"list.clipboard"] identifier:nil handler:^(__unused UIAction *a){
            UIPasteboard.generalPasteboard.string=detail.length?[NSString stringWithFormat:@"%@：%@",title,detail]:title;
        }]];
        return [UIMenu menuWithTitle:title children:items];
    }];
}
@end

static UIImage *ServiceListBadge(NSDictionary *service, UIColor *dot) {
    NSString *engine=service[@"engine"]?:@"python";
    NSString *title=@{@"node":@"Node",@"javascript":@"JS",@"jar":@"JAR"}[engine]?:@"PY";
    UIColor *ink=@{@"node":UIColor.systemGreenColor,@"javascript":UIColor.systemOrangeColor,@"jar":UIColor.systemPurpleColor}[engine]?:UIColor.systemBlueColor;
    UIGraphicsImageRenderer *renderer=[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(40,40)];
    return [[renderer imageWithActions:^(UIGraphicsImageRendererContext *context){
        [[ink colorWithAlphaComponent:0.14] setFill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0,0,36,36) cornerRadius:12] fill];
        NSDictionary *attrs=@{NSFontAttributeName:[UIFont boldSystemFontOfSize:title.length>2?12:14],NSForegroundColorAttributeName:[HostText() colorWithAlphaComponent:0.88]};
        CGSize size=[title sizeWithAttributes:attrs];
        [title drawAtPoint:CGPointMake(round(18-size.width/2),round(18-size.height/2)) withAttributes:attrs];
        [HostCard() setFill];[[UIBezierPath bezierPathWithOvalInRect:CGRectMake(26,26,14,14)] fill];
        [dot setFill];[[UIBezierPath bezierPathWithOvalInRect:CGRectMake(28,28,10,10)] fill];
    }] imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}
@interface ServicesViewController () <UITableViewDataSource, UITableViewDelegate, UISearchResultsUpdating>
@property(nonatomic) NSUInteger serviceSearchRevision;
@property(nonatomic,copy) NSSet<NSNumber *> *sharedPorts;
@property(nonatomic,strong) NSMutableSet<NSString *> *changingServiceIDs;
@property(nonatomic,strong) NSMutableDictionary<NSString *,NSNumber *> *changingServiceTargets;
@property(nonatomic,strong) NSMutableDictionary<NSString *,NSNumber *> *changingServiceGenerations;
@property(nonatomic,strong) UISegmentedControl *statusFilter;
@property(nonatomic,strong) UILabel *runtimeSummary;
- (NSArray *)rows:(NSInteger)section;
@property(nonatomic,copy) NSArray<NSNumber *> *filterCounts;
@property(nonatomic, strong) UITableView *table;
@property(nonatomic, strong) NSArray<NSDictionary *> *services;
@property(nonatomic, strong) UISearchController *search;
@property(nonatomic, strong) NSArray<NSArray<NSDictionary *> *> *sections;
@property(nonatomic, copy) NSArray<NSString *> *sectionTitles;
@property(nonatomic, copy) NSString *displayedRunningID;
@property(nonatomic, copy) NSString *displayedRuntimeStatus;
@property(nonatomic, strong) UILabel *emptyLabel;
- (void)add;
- (void)performServiceChange:(NSDictionary *)service enabled:(BOOL)enabled;
-  (void)refresh;
@end
@implementation ServicesViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = HostSelectedInterfaceStyle();
    self.title = @"资源服务";
    self.view.backgroundColor = HostBackground();
    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    self.table.backgroundColor = HostBackground();
    // Safe-area constraints already account for navigation insets.
    self.table.contentInsetAdjustmentBehavior=UIScrollViewContentInsetAdjustmentNever;
    self.table.rowHeight = UITableViewAutomaticDimension;
    self.table.estimatedRowHeight=70;
    self.table.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    UIRefreshControl *listRC = [UIRefreshControl new];
    listRC.tintColor = HostAccent();
    [listRC addTarget:self action:@selector(pullRefreshServicesList:) forControlEvents:UIControlEventValueChanged];
    self.table.refreshControl = listRC;
    self.table.dataSource = self;
    self.table.delegate = self;
    [self.view addSubview:self.table];
    [NSLayoutConstraint activateConstraints:@[
        [self.table.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [self.table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor]
    ]];
    __weak typeof(self) w=self;self.navigationItem.rightBarButtonItems=HostNavigationItems(@[
        @{@"icon":@"plus",@"title":@"添加服务",@"action":[UIAction actionWithHandler:^(UIAction *a){[w add];}]},
        @{@"icon":@"doc.text",@"title":@"总日志",@"action":[UIAction actionWithHandler:^(UIAction *a){if(w.onOpenLog)w.onOpenLog(nil);}]}]);
    self.search = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.search.searchResultsUpdater = self;
    self.search.obscuresBackgroundDuringPresentation = NO;
    self.search.searchBar.placeholder = @"搜索名称、端口或协议";
    self.search.searchBar.accessibilityLabel=@"搜索资源服务";
    self.search.searchBar.accessibilityHint=@"输入名称、端口、引擎或协议以筛选服务列表";
    self.navigationItem.searchController = self.search;
    self.navigationItem.hidesSearchBarWhenScrolling=NO;
    if(@available(iOS 16.0,*))self.navigationItem.preferredSearchBarPlacement=UINavigationItemSearchBarPlacementStacked;
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 260000
    if(@available(iOS 26.0,*))self.navigationItem.searchBarPlacementAllowsToolbarIntegration=NO;
#endif
    UIView *header=[[UIView alloc] initWithFrame:CGRectMake(0,0,self.view.bounds.size.width,88)];self.runtimeSummary=[[UILabel alloc] initWithFrame:CGRectMake(16,4,MAX(1,header.bounds.size.width-32),28)];self.runtimeSummary.autoresizingMask=UIViewAutoresizingFlexibleWidth;self.runtimeSummary.textColor=HostSecondaryText();self.runtimeSummary.font=HostMonospacedDigitFont(12.5,UIFontWeightMedium,UIFontTextStyleCaption1);self.runtimeSummary.adjustsFontForContentSizeCategory=YES;[header addSubview:self.runtimeSummary];self.statusFilter=[[UISegmentedControl alloc] initWithItems:@[@"全部",@"运行中",@"待处理",@"已停止"]];self.statusFilter.frame=CGRectMake(16,36,MAX(1,header.bounds.size.width-32),44);self.statusFilter.autoresizingMask=UIViewAutoresizingFlexibleWidth;self.statusFilter.selectedSegmentIndex=0;self.statusFilter.selectedSegmentTintColor=HostAccent();self.statusFilter.accessibilityLabel=@"服务状态筛选";self.statusFilter.accessibilityHint=@"选择全部、运行中、待处理或已停止分组";[self.statusFilter setTitleTextAttributes:@{NSForegroundColorAttributeName:HostText(),NSFontAttributeName:[[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption1] scaledFontForFont:[UIFont systemFontOfSize:13 weight:UIFontWeightMedium] maximumPointSize:18]} forState:UIControlStateNormal];[self.statusFilter setTitleTextAttributes:@{NSForegroundColorAttributeName:HostOnAccent(),NSFontAttributeName:[[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption1] scaledFontForFont:[UIFont systemFontOfSize:13 weight:UIFontWeightSemibold] maximumPointSize:18]} forState:UIControlStateSelected];[self.statusFilter addTarget:self action:@selector(statusFilterChanged) forControlEvents:UIControlEventValueChanged];[header addSubview:self.statusFilter];self.table.tableHeaderView=header;
    self.emptyLabel=[UILabel new];self.emptyLabel.text=@"还没有服务\n点右上角 + 添加服务，或从资源页导入脚本";self.emptyLabel.textAlignment=NSTextAlignmentCenter;self.emptyLabel.textColor=HostSecondaryText();self.emptyLabel.numberOfLines=0;self.emptyLabel.font=[UIFont preferredFontForTextStyle:UIFontTextStyleBody];self.emptyLabel.adjustsFontForContentSizeCategory=YES;self.table.backgroundView=self.emptyLabel;
    [self refresh];
}
- (void)reloadThemeAppearance {
    if(!self.isViewLoaded)return;
    self.overrideUserInterfaceStyle=HostSelectedInterfaceStyle();
    self.view.overrideUserInterfaceStyle=HostSelectedInterfaceStyle();
    self.view.backgroundColor=HostBackground();
    self.table.backgroundColor=HostBackground();
    self.runtimeSummary.textColor=HostSecondaryText();
    self.statusFilter.selectedSegmentTintColor=HostAccent();
    [self.statusFilter setTitleTextAttributes:@{NSForegroundColorAttributeName:HostText(),NSFontAttributeName:[[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption1] scaledFontForFont:[UIFont systemFontOfSize:13 weight:UIFontWeightMedium] maximumPointSize:18]} forState:UIControlStateNormal];
    [self.statusFilter setTitleTextAttributes:@{NSForegroundColorAttributeName:HostOnAccent(),NSFontAttributeName:[[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption1] scaledFontForFont:[UIFont systemFontOfSize:13 weight:UIFontWeightSemibold] maximumPointSize:18]} forState:UIControlStateSelected];
    self.emptyLabel.textColor=HostSecondaryText();
    [self.table reloadData];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    UIView *header=self.table.tableHeaderView;
    CGFloat width=CGRectGetWidth(self.table.bounds);
    if(!header||width<=32)return;
    CGFloat available=width-32;
    NSArray *labels=@[@"全部",@"运行",@"待处理",@"停止"];
    UIFont *font=[self.statusFilter titleTextAttributesForState:UIControlStateSelected][NSFontAttributeName]?:self.runtimeSummary.font;
    NSMutableArray *items=[NSMutableArray array];BOOL fits=self.filterCounts.count==4;
    for(NSUInteger i=0;i<self.filterCounts.count;i++){
        NSString *item=[NSString stringWithFormat:@"%@ %@",labels[i],self.filterCounts[i]];
        if([item sizeWithAttributes:@{NSFontAttributeName:font}].width+16>available/4)fits=NO;
        [items addObject:item];
    }
    for(NSUInteger i=0;i<labels.count;i++){
        NSString *title=fits?items[i]:labels[i];
        if(![[self.statusFilter titleForSegmentAtIndex:i] isEqual:title])[self.statusFilter setTitle:title forSegmentAtIndex:i];
    }
    self.runtimeSummary.hidden=fits;self.runtimeSummary.numberOfLines=0;
    CGFloat summaryHeight=fits?0:MAX(28,ceil([self.runtimeSummary sizeThatFits:CGSizeMake(available,CGFLOAT_MAX)].height));
    CGFloat filterHeight=MAX(44,ceil(self.runtimeSummary.font.lineHeight)+16);
    CGFloat total=summaryHeight+filterHeight+16;
    if(fabs(CGRectGetHeight(header.frame)-total)>0.5 || fabs(CGRectGetWidth(header.frame)-width)>0.5){
        header.frame=CGRectMake(0,0,width,total);
        self.table.tableHeaderView=header;
    }
    self.runtimeSummary.frame=CGRectMake(16,4,available,summaryHeight);
    self.statusFilter.frame=CGRectMake(16,summaryHeight+8,available,filterHeight);
}
- (void)reloadServiceRow:(NSString *)identifier {
    for(NSIndexPath *ip in self.table.indexPathsForVisibleRows){
        if([[[self rows:ip.section][ip.row] objectForKey:@"id"] isEqual:identifier]){
            [self.table reloadRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationNone];break;
        }
    }
}
- (void)pullRefreshServicesList:(UIRefreshControl *)sender { self.displayedRunningID=nil; [self refresh]; [sender endRefreshing]; }
- (void)statusFilterChanged {HostHapticSelection();self.displayedRunningID=nil;[self refresh];}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [NSNotificationCenter.defaultCenter removeObserver:self name:PyHostRuntimeStateDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(runtimeStateDidChange) name:PyHostRuntimeStateDidChangeNotification object:nil];
    [self refresh];
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [NSNotificationCenter.defaultCenter removeObserver:self name:PyHostRuntimeStateDidChangeNotification object:nil];
}
- (void)dealloc {[NSNotificationCenter.defaultCenter removeObserver:self];}
- (void)runtimeStateDidChange {if(!NSThread.isMainThread){__weak typeof(self) weakSelf=self;dispatch_async(dispatch_get_main_queue(),^{[weakSelf runtimeStateDidChange];});return;}if(!self.isViewLoaded)return;if(!self.changingServiceIDs.count)[self refresh];}
- (void)refresh {
    NSArray *all = [ServiceStore services];
    NSString *q = [self.search.searchBar.text.lowercaseString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]?:@"";
    NSArray *filtered =
        q.length ? [all filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *s,
                                                                                          NSDictionary *b) {
                          // 排查端口冲突时常按端口或协议找服务：只按名称搜不到。
                          NSString *name=[s[@"name"] lowercaseString]?:@"";
                          NSString *identifier=[s[@"id"] lowercaseString]?:@"";
                          NSString *engine=[s[@"engine"] lowercaseString]?:@"";
                          NSString *protocol=[s[@"protocol"] lowercaseString]?:@"";
                          NSString *port=[s[@"port"] description]?:@"";
                          NSString *epg=[[ServiceStore epgURLForService:s] lowercaseString]?:@"";
                          return [name containsString:q]||[identifier containsString:q]||[engine containsString:q]||[protocol containsString:q]||[port containsString:q]||[epg containsString:q];
                        }]]
                 : all;
    NSMutableArray *runningIDs=[NSMutableArray array];for(NSDictionary *service in filtered)if([PyHost isRunningServiceIdentifier:service[@"id"]])[runningIDs addObject:service[@"id"]];[runningIDs sortUsingSelector:@selector(compare:)];
    NSString *runningID=[runningIDs componentsJoinedByString:@","];
    NSMutableArray *statuses=[NSMutableArray array];for(NSDictionary *service in filtered)[statuses addObject:[PyHost runtimeStatusDescriptionForServiceIdentifier:service[@"id"]]];
    NSString *runtimeStatus=[statuses componentsJoinedByString:@" · "];
    if(filtered.count && [self.services isEqualToArray:filtered] && [self.displayedRunningID isEqualToString:runningID] && [self.displayedRuntimeStatus isEqualToString:runtimeStatus])return;
    NSCountedSet *ports=[NSCountedSet set];
    NSMutableSet *duplicates=[NSMutableSet set];
    for(NSDictionary *service in all){
        NSInteger port=[service[@"port"] integerValue];
        if(port<1||port>65535)continue;
        [ports addObject:@(port)];
        if([ports countForObject:@(port)]>1)[duplicates addObject:@(port)];
    }
    self.sharedPorts=duplicates;
    self.services=filtered;self.displayedRunningID=runningID;self.displayedRuntimeStatus=runtimeStatus;
    NSMutableArray *running=[NSMutableArray array], *pending=[NSMutableArray array], *stopped=[NSMutableArray array];
    for(NSDictionary *service in filtered){NSString *identifier=service[@"id"];NSMutableArray *target=([PyHost isStartingServiceIdentifier:identifier]||[PyHost hasUncertainSessionForServiceIdentifier:identifier])?pending:([PyHost isRunningServiceIdentifier:identifier]?running:([PyHost isManagedServiceIdentifier:identifier]?pending:stopped));[target addObject:service];}
    NSMutableArray *visibleSections=[NSMutableArray array];NSMutableArray *titles=[NSMutableArray array];
    if(running.count){[visibleSections addObject:running];[titles addObject:@"运行中"];}
    if(pending.count){[visibleSections addObject:pending];[titles addObject:@"启停结果待确认"];}
    if(stopped.count){[visibleSections addObject:stopped];[titles addObject:@"已停止"];}
    self.filterCounts=@[@(filtered.count),@(running.count),@(pending.count),@(stopped.count)];[self.view setNeedsLayout];
    self.runtimeSummary.text=[NSString stringWithFormat:@"运行 %lu · 待处理 %lu · 已停止 %lu",(unsigned long)running.count,(unsigned long)pending.count,(unsigned long)stopped.count];
    NSInteger scope=self.statusFilter.selectedSegmentIndex;if(scope>0){NSArray *chosen=@[running,pending,stopped][scope-1];visibleSections=[NSMutableArray array];titles=[NSMutableArray array];if(chosen.count){[visibleSections addObject:chosen];[titles addObject:@[@"运行中",@"启停结果待确认",@"已停止"][scope-1]];}}
    BOOL sameGroups=[self.sections isEqualToArray:visibleSections]&&[self.sectionTitles isEqualToArray:titles];
    CGPoint offset=self.table.contentOffset;
    BOOL preserve=[self.sections count]>0&&!self.table.dragging&&!self.table.decelerating&&!self.table.refreshControl.refreshing;
    self.sections=visibleSections;self.sectionTitles=titles;
    self.emptyLabel.hidden=visibleSections.count>0;
    self.emptyLabel.text=q.length?@"没有匹配的服务":(scope>0?@"当前分组暂无服务":@"还没有服务\n点右上角 + 添加服务，或从资源页导入脚本");
    if(sameGroups){
        NSArray *visible=self.table.indexPathsForVisibleRows;
        if(visible.count)[self.table reloadRowsAtIndexPaths:visible withRowAnimation:UITableViewRowAnimationNone];
        return;
    }
    [self.table reloadData];
    if(preserve){[self.table layoutIfNeeded];offset.y=MAX(0,MIN(offset.y,self.table.contentSize.height-self.table.bounds.size.height));self.table.contentOffset=offset;}
}
- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    NSUInteger revision=++self.serviceSearchRevision;
    if(searchController.searchBar.searchTextField.markedTextRange)return;
    if(!searchController.searchBar.text.length){[self refresh];return;}
    __weak typeof(self) weakSelf=self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,100*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        if(weakSelf.serviceSearchRevision==revision)[weakSelf refresh];
    });
}
- (void)add {
    if(self.onImportResource){
        __weak typeof(self) weakSelf=self;
        NSArray<HostGlassSheetAction *> *actions=@[
            [HostGlassSheetAction actionWithTitle:@"导入资源 · URL / 文件 / 文件夹" subtitle:@"自动识别 M3U、TVBox 合集或本地脚本" value:nil icon:@"square.and.arrow.down.on.square" tint:HostAccent() destructive:NO selected:NO handler:^{ServicesViewController *self=weakSelf;if(self.onImportResource)self.onImportResource();}],
            [HostGlassSheetAction actionWithTitle:@"添加 Python HTTP 服务" subtitle:@"手动新建自定义本机脚本与端口配置" value:nil icon:@"terminal.fill" tint:UIColor.systemBlueColor destructive:NO selected:NO handler:^{ServiceEditorViewController *editor=[ServiceEditorViewController new];[weakSelf.navigationController pushViewController:editor animated:YES];}]
        ];
        [HostGlassActionSheetViewController presentOn:self
                                                title:@"添加资源"
                                             subtitle:@"选择通过统一导入向导添加，或手动创建本机 Python HTTP 服务。"
                                            badgeText:@"资源服务"
                                           badgeColor:HostAccent()
                                             sections:@[[HostGlassSheetSection sectionWithTitle:@"添加方式" actions:actions]]
                                           sourceView:self.view];
        return;
    }
    ServiceEditorViewController *v = [ServiceEditorViewController new];
    [self.navigationController pushViewController:v animated:YES];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.sections.count;
}
- (NSArray *)rows:(NSInteger)section {
    return section<self.sections.count?self.sections[section]:@[];
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return [self rows:section].count;
}
- (void)tableView:(UITableView *)tableView willDisplayHeaderView:(UIView *)view forSection:(NSInteger)section { HostStyleSectionHeaderView(view); }
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section<self.sectionTitles.count?[NSString stringWithFormat:@"%@ · %lu",self.sectionTitles[section],(unsigned long)[self rows:section].count]:nil;
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)ip {
    NSDictionary *s = [self rows:ip.section][ip.row];
    UITableViewCell *c = [tableView dequeueReusableCellWithIdentifier:@"service.session"];
    if(!c)c=[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"service.session"];
    // 运行中只代表进程/会话活跃，不代表接口健康或能播：不用绿色底暗示“健康”。
    c.backgroundColor = HostCard();
    c.layer.cornerRadius = 14;c.layer.cornerCurve = kCACornerCurveContinuous;
    c.clipsToBounds = YES;
    c.layer.borderWidth = 0;
    c.textLabel.numberOfLines=2;
    c.accessoryView=nil;c.accessoryType=UITableViewCellAccessoryNone;c.imageView.image=nil;c.selectionStyle=UITableViewCellSelectionStyleDefault;
    NSString *name=s[@"name"]?:@"";
    NSString *suffix=[s[@"engine"] isEqual:@"javascript"]?@" JS 版":([s[@"engine"] isEqual:@"python"]?@" Python 版":nil);
    c.textLabel.text=suffix&&name.length>suffix.length&&[name hasSuffix:suffix]?[name substringToIndex:name.length-suffix.length]:name;
    c.textLabel.accessibilityLabel=name;
    c.textLabel.textColor = HostText();
    c.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    c.textLabel.adjustsFontForContentSizeCategory=YES;
    NSString *status=[PyHost runtimeStatusDescriptionForServiceIdentifier:s[@"id"]];
    NSString *state=status;
    if([status isEqual:@"该服务的运行会话活跃 · HTTP 健康状态未知"])state=@"运行中 · HTTP 状态未知";
    if([status isEqual:@"已停止 · HTTP 健康状态未知"])state=@"已停止";
    if([status hasPrefix:@"启动异常"])state=@"启动异常 · 查看详情";
    NSString *source=[s[@"builtin"] boolValue]?@"内置服务":@"本地脚本";
    NSInteger port=[s[@"port"] integerValue];
    if([self.sharedPorts containsObject:@(port)])source=[source stringByAppendingFormat:@" · 端口 %ld 重复",(long)port];
    c.detailTextLabel.text=[state isEqual:@"已停止"]?source:[NSString stringWithFormat:@"%@ · %@",source,state];
    c.detailTextLabel.numberOfLines = 0;c.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    c.detailTextLabel.adjustsFontForContentSizeCategory=YES;
    c.detailTextLabel.textColor = HostSecondaryText();
    UIButton *control=[UIButton buttonWithType:UIButtonTypeSystem];NSString *identifier=s[@"id"]?:@"";
    BOOL busy=[self.changingServiceIDs containsObject:identifier],managed=[PyHost isManagedServiceIdentifier:identifier],starting=[PyHost isStartingServiceIdentifier:identifier],uncertain=[PyHost hasUncertainSessionForServiceIdentifier:identifier];
    BOOL target=[[self.changingServiceTargets objectForKey:identifier] boolValue];
    NSString *controlTitle=busy?(target?@"正在启动…":@"正在停止…"):(starting?@"启动中…":(uncertain?@"停止并清理":(managed?@"停止":@"启动")));
    [control setTitle:controlTitle forState:UIControlStateNormal];
    control.titleLabel.font=[[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption1] scaledFontForFont:[UIFont systemFontOfSize:13 weight:UIFontWeightSemibold]];control.titleLabel.adjustsFontForContentSizeCategory=YES;
    control.titleLabel.numberOfLines=2;
    control.titleLabel.textAlignment=NSTextAlignmentCenter;
    CGFloat width=MIN(108,MAX(58,ceil(control.titleLabel.intrinsicContentSize.width)+24));
    CGFloat height=MAX(44,ceil([control.titleLabel sizeThatFits:CGSizeMake(width-8,CGFLOAT_MAX)].height)+8);
    control.frame=CGRectMake(0,0,width,height);control.enabled=!busy&&!starting;control.backgroundColor=managed?HostNeutralSurface():HostSelectedSurface();control.tintColor=managed?HostText():HostAccent();control.layer.cornerRadius=MIN(22,height/2);control.layer.cornerCurve=kCACornerCurveContinuous;control.layer.borderWidth=0;HostSetLayerBorderColor(control,managed?HostBorder():[HostAccent() colorWithAlphaComponent:0.35]);HostInstallPressFeedback(control);control.accessibilityIdentifier=identifier;control.accessibilityLabel=busy?(target?@"正在启动服务":@"正在停止服务"):(starting?@"服务启动中":(uncertain?@"停止并清理不确定会话":(managed?@"停止服务":@"启动服务")));
    control.accessibilityHint=managed?@"停止此资源服务":@"启动此资源服务";
    control.accessibilityTraits=UIAccessibilityTraitButton;
    BOOL running=[PyHost isRunningServiceIdentifier:identifier];
    BOOL pending=busy||starting||uncertain||(managed&&!running)||[status hasPrefix:@"启动异常"];
    control.accessibilityValue=pending?state:(running?@"运行中":@"已停止");
    c.imageView.image=ServiceListBadge(s,pending?UIColor.systemOrangeColor:(running?UIColor.systemGreenColor:UIColor.systemGrayColor));
    if(busy||starting){
        UIActivityIndicatorView *spinner=[[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        spinner.center=CGPointMake(width/2,height/2);[control addSubview:spinner];[spinner startAnimating];[control setTitle:@"" forState:UIControlStateDisabled];
    }
    c.detailTextLabel.accessibilityLabel=[NSString stringWithFormat:@"%@，%@，%@",ServiceEngineName(s),source,status];
    [control addTarget:self action:@selector(changeService:) forControlEvents:UIControlEventTouchUpInside];c.accessoryView=control;
    c.accessibilityTraits=UIAccessibilityTraitButton;
    if(!c.accessibilityHint.length)c.accessibilityHint=@"点按查看服务详情，长按可复制访问地址";
    c.imageView.accessibilityElementsHidden=YES;
    return c;
}
- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)ip point:(CGPoint)point {
    NSArray *sectionRows=[self rows:ip.section];
    if(ip.row<0||ip.row>=(NSInteger)sectionRows.count)return nil;
    NSDictionary *service=sectionRows[ip.row];
    NSString *identifier=service[@"id"]?:@"";
    if(!identifier.length)return nil;
    __weak typeof(self) weakSelf=self;
    BOOL running=[PyHost isRunningServiceIdentifier:identifier];
    BOOL managed=[PyHost isManagedServiceIdentifier:identifier];
    return [UIContextMenuConfiguration configurationWithIdentifier:identifier previewProvider:nil actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested){
        NSMutableArray<UIAction *> *actions=[NSMutableArray array];
        [actions addObject:[UIAction actionWithTitle:managed?@"停止服务":@"启动服务" image:[UIImage systemImageNamed:managed?@"stop.circle":@"play.circle"] identifier:nil handler:^(__unused UIAction *a){[weakSelf performServiceChange:service enabled:!managed];}]];
        if(running&&weakSelf.onRestartService){
            [actions addObject:[UIAction actionWithTitle:@"重启服务" image:[UIImage systemImageNamed:@"arrow.triangle.2.circlepath"] identifier:nil handler:^(__unused UIAction *a){
                ServicesViewController *owner=weakSelf;if(!owner||!owner.onRestartService)return;
                if(!owner.changingServiceIDs)owner.changingServiceIDs=[NSMutableSet set];
                if(!owner.changingServiceTargets)owner.changingServiceTargets=[NSMutableDictionary dictionary];
                if(!owner.changingServiceGenerations)owner.changingServiceGenerations=[NSMutableDictionary dictionary];
                if([owner.changingServiceIDs containsObject:identifier])return;
                NSUInteger opGen=[owner.changingServiceGenerations[identifier] unsignedIntegerValue]+1;
                owner.changingServiceGenerations[identifier]=@(opGen);
                [owner.changingServiceIDs addObject:identifier];owner.changingServiceTargets[identifier]=@YES;[owner reloadServiceRow:identifier];
                owner.onRestartService(service,^(NSError *error){
                    dispatch_async(dispatch_get_main_queue(),^{
                        ServicesViewController *cb=weakSelf;if(!cb||[cb.changingServiceGenerations[identifier] unsignedIntegerValue]!=opGen)return;
                        [cb.changingServiceIDs removeObject:identifier];[cb.changingServiceTargets removeObjectForKey:identifier];
                        cb.displayedRunningID=nil;[cb refresh];
                        if(error){
                            UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"重启服务失败" message:error.localizedDescription?:@"服务未重新启动，请查看运行日志。" preferredStyle:UIAlertControllerStyleAlert];
                            if(cb.onOpenLog)[alert addAction:[UIAlertAction actionWithTitle:@"查看日志" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *act){cb.onOpenLog(service);}]];
                            [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
                            [cb presentViewController:alert animated:YES completion:nil];
                        }
                    });
                });
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,30*NSEC_PER_SEC),dispatch_get_main_queue(),^{
                    ServicesViewController *to=weakSelf;if(!to||[to.changingServiceGenerations[identifier] unsignedIntegerValue]!=opGen||![to.changingServiceIDs containsObject:identifier])return;
                    [to.changingServiceIDs removeObject:identifier];[to.changingServiceTargets removeObjectForKey:identifier];
                    to.displayedRunningID=nil;[to refresh];
                });
            }]];
        }
        if(weakSelf.onOpenResource){
            [actions addObject:[UIAction actionWithTitle:@"打开资源详情与配置" image:[UIImage systemImageNamed:@"slider.horizontal.3"] identifier:nil handler:^(__unused UIAction *a){weakSelf.onOpenResource(service);}]];
        }
        if(weakSelf.onOpenLog){
            [actions addObject:[UIAction actionWithTitle:@"查看运行日志" image:[UIImage systemImageNamed:@"doc.text"] identifier:nil handler:^(__unused UIAction *a){weakSelf.onOpenLog(service);}]];
        }
        NSString *endpoint=[NSString stringWithFormat:@"http://127.0.0.1:%@",service[@"port"]?:@8767];
        [actions addObject:[UIAction actionWithTitle:@"复制本机访问地址" image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil handler:^(__unused UIAction *a){UIPasteboard.generalPasteboard.string=endpoint;}]];
        return [UIMenu menuWithTitle:service[@"name"]?:@"服务操作" children:actions];
    }];
}
- (void)changeService:(UIButton *)sender {
    NSString *identifier=sender.accessibilityIdentifier;if(!identifier.length||[self.changingServiceIDs containsObject:identifier])return;
    NSDictionary *service=nil;for(NSDictionary *candidate in self.services)if([candidate[@"id"] isEqual:identifier]){service=candidate;break;}if(!service)return;
    BOOL enabled=[PyHost hasUncertainSessionForServiceIdentifier:identifier]?NO:![PyHost isManagedServiceIdentifier:identifier];[self performServiceChange:service enabled:enabled];
}
- (void)performServiceChange:(NSDictionary *)service enabled:(BOOL)enabled {
    NSString *identifier=[service[@"id"] description];if(!identifier.length)return;
    if(!self.onChangeService){if(self.onToggleService)self.onToggleService(service,enabled);return;}
    if(!self.changingServiceIDs)self.changingServiceIDs=[NSMutableSet set];if(!self.changingServiceTargets)self.changingServiceTargets=[NSMutableDictionary dictionary];if(!self.changingServiceGenerations)self.changingServiceGenerations=[NSMutableDictionary dictionary];if([self.changingServiceIDs containsObject:identifier])return;
    NSUInteger opGen=[self.changingServiceGenerations[identifier] unsignedIntegerValue]+1;self.changingServiceGenerations[identifier]=@(opGen);
    [self.changingServiceIDs addObject:identifier];self.changingServiceTargets[identifier]=@(enabled);[self reloadServiceRow:identifier];
    __weak typeof(self) weakSelf=self;
    self.onChangeService(service,enabled,^(NSError *error){dispatch_async(dispatch_get_main_queue(),^{ServicesViewController *owner=weakSelf;if(!owner||[owner.changingServiceGenerations[identifier] unsignedIntegerValue]!=opGen)return;[owner.changingServiceIDs removeObject:identifier];[owner.changingServiceTargets removeObjectForKey:identifier];owner.displayedRunningID=nil;[owner refresh];
        if(error){UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"服务操作失败" message:error.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"重试" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action){[owner performServiceChange:service enabled:enabled];}]];
            if(owner.onOpenLog)[alert addAction:[UIAlertAction actionWithTitle:@"查看日志" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action){owner.onOpenLog(service);}]];
            [alert addAction:[UIAlertAction actionWithTitle:@"完成" style:UIAlertActionStyleCancel handler:nil]];[owner presentViewController:alert animated:YES completion:nil];}
    });});
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,30*NSEC_PER_SEC),dispatch_get_main_queue(),^{
        ServicesViewController *owner=weakSelf;if(!owner||[owner.changingServiceGenerations[identifier] unsignedIntegerValue]!=opGen||![owner.changingServiceIDs containsObject:identifier])return;
        [owner.changingServiceIDs removeObject:identifier];[owner.changingServiceTargets removeObjectForKey:identifier];owner.displayedRunningID=nil;[owner refresh];
    });
}
- (void)toggle:(UISwitch *)sender {
    for (NSDictionary *s in self.services)
        if ([s[@"id"] isEqualToString:sender.accessibilityIdentifier]) {
            if (self.onToggleService)
                self.onToggleService(s, sender.on);
            break;
        }
    self.displayedRunningID=nil; // Restore the switch while asynchronous start/stop completes.
    [self refresh];
}
- (void)tableView:(UITableView *)tableView didHighlightRowAtIndexPath:(NSIndexPath *)ip { UITableViewCell *c=[tableView cellForRowAtIndexPath:ip]; if(!c||UIAccessibilityIsReduceMotionEnabled())return; [UIView animateWithDuration:0.10 delay:0 usingSpringWithDamping:0.8 initialSpringVelocity:0.2 options:UIViewAnimationOptionBeginFromCurrentState|UIViewAnimationOptionAllowUserInteraction animations:^{c.transform=CGAffineTransformMakeScale(0.982,0.982);} completion:nil]; }
- (void)tableView:(UITableView *)tableView didUnhighlightRowAtIndexPath:(NSIndexPath *)ip { UITableViewCell *c=[tableView cellForRowAtIndexPath:ip]; if(!c)return; [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.75 initialSpringVelocity:0.2 options:UIViewAnimationOptionBeginFromCurrentState|UIViewAnimationOptionAllowUserInteraction animations:^{c.transform=CGAffineTransformIdentity;} completion:nil]; }
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tableView deselectRowAtIndexPath:ip animated:YES];
    ServiceDetailViewController *v = [ServiceDetailViewController new];
    v.service = [self rows:ip.section][ip.row];
    v.onToggle = self.onToggleService;
    v.onChangeService=self.onChangeService;v.onOpenResource=self.onOpenResource;
    v.onRestart = self.onRestartService;
    v.onApplyService = self.onApplyService;
    v.onLog = self.onOpenLog;
    v.onSubscribe = self.onSubscribe;
    v.onBrowseService=self.onBrowseService;
    [self.navigationController pushViewController:v animated:YES];
}
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if(previousTraitCollection&&([self.traitCollection hasDifferentColorAppearanceComparedToTraitCollection:previousTraitCollection]||![previousTraitCollection.preferredContentSizeCategory isEqual:self.traitCollection.preferredContentSizeCategory])){
        HostRefreshAppearanceLayers(self.view.window);
        [self reloadThemeAppearance];
    }
}
@end
