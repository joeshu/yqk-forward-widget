#import "MediaWebViewController.h"
#import "HostTheme.h"
#import "RuntimeDiagnostics.h"
#import "MediaPlaybackHeaders.h"
#import "TVBoxCatalogStore.h"
#import <WebKit/WebKit.h>
#import <arpa/inet.h>
static BOOL MediaWebHostIsLoopbackOrPrivate(NSString *rawHost) {
    NSString *host = [[rawHost ?: @"" stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
    while ([host hasSuffix:@"."]) host = [host substringToIndex:host.length - 1];
    if ([host hasPrefix:@"["] && [host hasSuffix:@"]"] && host.length >= 2) {
        host = [host substringWithRange:NSMakeRange(1, host.length - 2)];
    }
    if (!host.length) return NO;
    if ([host isEqualToString:@"localhost"] || [host isEqualToString:@"localhost.localdomain"] || [host hasSuffix:@".localhost"] || [host hasSuffix:@".local"]) return YES;
    struct in_addr v4;
    if (inet_aton(host.UTF8String, &v4) == 1) {
        uint32_t addr = ntohl(v4.s_addr);
        uint8_t a = (addr >> 24) & 0xff, b = (addr >> 16) & 0xff;
        if (a == 0 || a == 127 || a == 10) return YES;
        if (a == 169 && b == 254) return YES;
        if (a == 172 && b >= 16 && b <= 31) return YES;
        if (a == 192 && b == 168) return YES;
        if (a == 100 && b >= 64 && b <= 127) return YES;
        return NO;
    }
    NSRange zoneRange = [host rangeOfString:@"%"];
    if (zoneRange.location != NSNotFound) host = [host substringToIndex:zoneRange.location];
    struct in6_addr v6;
    if (inet_pton(AF_INET6, host.UTF8String, &v6) == 1) {
        if (IN6_IS_ADDR_LOOPBACK(&v6) || IN6_IS_ADDR_UNSPECIFIED(&v6) || IN6_IS_ADDR_LINKLOCAL(&v6)) return YES;
        if (v6.s6_addr[0] == 0xfc || v6.s6_addr[0] == 0xfd) return YES;
        if (IN6_IS_ADDR_V4MAPPED(&v6)) {
            uint8_t a = v6.s6_addr[12], b = v6.s6_addr[13];
            if (a == 0 || a == 127 || a == 10) return YES;
            if (a == 169 && b == 254) return YES;
            if (a == 172 && b >= 16 && b <= 31) return YES;
            if (a == 192 && b == 168) return YES;
            if (a == 100 && b >= 64 && b <= 127) return YES;
        }
        return NO;
    }
    return NO;
}
static BOOL MediaWebIsOfficialWatchPageURL(NSURL *url) {
    if (![url.scheme.lowercaseString isEqual:@"https"]) return NO;
    NSString *host=url.host.lowercaseString?:@"";
    return [@[@"youku.com",@"www.youku.com",@"v.youku.com",@"m.youku.com",@"v.qq.com",@"m.v.qq.com"] containsObject:host];
}
@interface MediaWebViewController () <WKNavigationDelegate>
@property(nonatomic, copy) NSDictionary *result;
@property(nonatomic) BOOL configurationPage;
@property(nonatomic) BOOL didClose;
@property(nonatomic) BOOL resolvingMedia;
@property(nonatomic) BOOL observingWebKVO;
@property(nonatomic) NSUInteger mediaGeneration;
@property(nonatomic) NSUInteger promptGeneration;
@property(nonatomic) NSUInteger navigationGeneration;
@property(nonatomic,strong) UIBarButtonItem *nativeButton;
@property(nonatomic, strong) WKWebView *web;
@property(nonatomic, strong) UIActivityIndicatorView *spinner;
@property(nonatomic, strong) UIProgressView *webProgressView;
@property(nonatomic, strong) UIView *statusCard;
@property(nonatomic, strong) UILabel *statusLabel;
- (nullable NSURL *)resultURL;
- (void)installCookieHeader:(NSString *)cookie forURL:(NSURL *)url completion:(dispatch_block_t)completion;
- (void)loadInitialPageAtURL:(NSURL *)url cookie:(NSString *)cookie;
- (void)showStatusMessage:(NSString *)message;
- (void)showTransientPrompt:(NSString *)message;
- (void)removeWebKVOIfNeeded;
- (void)refresh;
-  (void)failed:(NSError *)error;
@end
@implementation MediaWebViewController
- (instancetype)initWithResult:(NSDictionary *)result title:(NSString *)title {if((self=[super init])){_result=result;self.title=title;}return self;}
- (nullable NSURL *)resultURL {
    NSString *raw=[self.result[@"url"] isKindOfClass:NSString.class]?self.result[@"url"]:nil;
    return raw.length?[NSURL URLWithString:raw]:nil;
}
- (void)viewDidLoad {
    [super viewDidLoad];self.overrideUserInterfaceStyle=HostSelectedInterfaceStyle();self.view.backgroundColor=HostBackground();self.view.tintColor=HostAccent();
    self.navigationItem.leftBarButtonItem=[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(close)];
    UIBarButtonItem *refresh=[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh target:self action:@selector(refresh)];
    __weak typeof(self) weakSelf=self;
    UIMenuElement *navElement=[UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)){
        MediaWebViewController *owner=weakSelf;
        UIAction *backAction=[UIAction actionWithTitle:@"后退上一页" image:[UIImage systemImageNamed:@"chevron.backward"] identifier:nil handler:^(__unused UIAction *a){if(weakSelf.web.canGoBack){HostHapticImpactLight();[weakSelf.web goBack];}}];
        if(!owner||!owner.web.canGoBack)backAction.attributes=UIMenuElementAttributesDisabled;
        UIAction *forwardAction=[UIAction actionWithTitle:@"前进下一页" image:[UIImage systemImageNamed:@"chevron.forward"] identifier:nil handler:^(__unused UIAction *a){if(weakSelf.web.canGoForward){HostHapticImpactLight();[weakSelf.web goForward];}}];
        if(!owner||!owner.web.canGoForward)forwardAction.attributes=UIMenuElementAttributesDisabled;
        completion(@[backAction,forwardAction]);
    }];
    UIAction *copyURLAction=[UIAction actionWithTitle:@"复制当前网页地址" image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil handler:^(__unused UIAction *a){NSString *current=weakSelf.web.URL.absoluteString?:weakSelf.resultURL.absoluteString;if([current isKindOfClass:NSString.class]&&current.length){UIPasteboard.generalPasteboard.string=current;[weakSelf showTransientPrompt:@"已复制当前网页地址"];}}];
    UIAction *openSafariAction=[UIAction actionWithTitle:@"在系统浏览器中打开" image:[UIImage systemImageNamed:@"safari"] identifier:@"media.web.safari" handler:^(__unused UIAction *a){NSURL *u=weakSelf.web.URL?:weakSelf.resultURL;NSString *h=u.host.lowercaseString?:@"";BOOL loop=[h isEqualToString:@"127.0.0.1"]||[h isEqualToString:@"localhost"]||[h isEqualToString:@"::1"];if(u&&[@[@"http",@"https"] containsObject:u.scheme.lowercaseString]&&!loop)[UIApplication.sharedApplication openURL:u options:@{} completionHandler:nil];else [weakSelf showTransientPrompt:@"本机配置页仅限应用内打开"];}];
    UIBarButtonItem *more=[[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"] menu:[UIMenu menuWithTitle:@"网页操作" children:@[navElement,copyURLAction,openSafariAction]]];
    more.accessibilityIdentifier=@"media.web.more";
    more.accessibilityLabel=@"更多网页操作";
    BOOL officialWatchPage=MediaWebIsOfficialWatchPageURL(self.resultURL);
    if(!officialWatchPage&&(self.onTryNativePlayback||self.onResolvedMedia)){UIBarButtonItem *native=[[UIBarButtonItem alloc] initWithTitle:@"原生播放" style:UIBarButtonItemStylePlain target:self action:@selector(tryNativePlayback)];self.nativeButton=native;self.navigationItem.rightBarButtonItems=@[native,more,refresh];}else self.navigationItem.rightBarButtonItems=@[more,refresh];
    WKWebViewConfiguration *configuration=[WKWebViewConfiguration new];configuration.websiteDataStore=WKWebsiteDataStore.nonPersistentDataStore;configuration.allowsInlineMediaPlayback=YES;configuration.mediaTypesRequiringUserActionForPlayback=WKAudiovisualMediaTypeNone;
    if(![self.result[@"configurationPage"] boolValue]){
        NSString *adCatalogID=[self.result[@"catalogID"] isKindOfClass:NSString.class]?self.result[@"catalogID"]:nil;
        NSString *ruleJSON=[TVBoxCatalogStore adBlockContentRuleListJSONForCatalogID:adCatalogID];
        if(ruleJSON.length){
            static NSString *cachedWebRuleJSON=nil;static WKContentRuleList *cachedWebRuleList=nil;
            __weak WKUserContentController *weakUCC=configuration.userContentController;
            if(cachedWebRuleList&&[cachedWebRuleJSON isEqualToString:ruleJSON]){[weakUCC addContentRuleList:cachedWebRuleList];}
            else{[WKContentRuleListStore.defaultStore compileContentRuleListForIdentifier:@"cctv.tvbox.ads.web" encodedContentRuleList:ruleJSON completionHandler:^(WKContentRuleList *ruleList,NSError *ruleErr){if(ruleList){cachedWebRuleJSON=[ruleJSON copy];cachedWebRuleList=ruleList;[weakUCC addContentRuleList:ruleList];}}];}
        }
    }
    self.web=[[WKWebView alloc] initWithFrame:self.view.bounds configuration:configuration];self.web.autoresizingMask=UIViewAutoresizingFlexibleWidth|UIViewAutoresizingFlexibleHeight;self.web.navigationDelegate=self;self.web.allowsBackForwardNavigationGestures=YES;UIRefreshControl *webRefresh=[UIRefreshControl new];webRefresh.tintColor=HostAccent();[webRefresh addTarget:self action:@selector(refresh) forControlEvents:UIControlEventValueChanged];self.web.scrollView.keyboardDismissMode=UIScrollViewKeyboardDismissModeOnDrag;self.web.scrollView.refreshControl=webRefresh;[self.web addObserver:self forKeyPath:@"estimatedProgress" options:NSKeyValueObservingOptionNew context:NULL];[self.web addObserver:self forKeyPath:@"title" options:NSKeyValueObservingOptionNew context:NULL];self.observingWebKVO=YES;[self.view addSubview:self.web];
    self.webProgressView=[[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleBar];self.webProgressView.translatesAutoresizingMaskIntoConstraints=NO;self.webProgressView.progressTintColor=HostAccent();self.webProgressView.trackTintColor=UIColor.clearColor;self.webProgressView.accessibilityIdentifier=@"media.web.progress";[self.view addSubview:self.webProgressView];
    [NSLayoutConstraint activateConstraints:@[[self.webProgressView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],[self.webProgressView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],[self.webProgressView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],[self.webProgressView.heightAnchor constraintEqualToConstant:2.5]]];
    self.spinner=[[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];self.spinner.center=self.view.center;self.spinner.autoresizingMask=UIViewAutoresizingFlexibleLeftMargin|UIViewAutoresizingFlexibleRightMargin|UIViewAutoresizingFlexibleTopMargin|UIViewAutoresizingFlexibleBottomMargin;[self.view addSubview:self.spinner];
    self.statusCard=[UIView new];self.statusCard.translatesAutoresizingMaskIntoConstraints=NO;HostStyleGlassCard(self.statusCard,16);self.statusCard.hidden=YES;[self.view addSubview:self.statusCard];
    self.statusLabel=[UILabel new];self.statusLabel.translatesAutoresizingMaskIntoConstraints=NO;self.statusLabel.numberOfLines=0;self.statusLabel.textAlignment=NSTextAlignmentCenter;self.statusLabel.font=[UIFont preferredFontForTextStyle:UIFontTextStyleBody];self.statusLabel.adjustsFontForContentSizeCategory=YES;self.statusLabel.textColor=HostSecondaryText();self.statusLabel.hidden=YES;[self.statusCard addSubview:self.statusLabel];
    [NSLayoutConstraint activateConstraints:@[[self.statusCard.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],[self.statusCard.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor constant:48],[self.statusCard.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:24],[self.statusCard.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-24],[self.statusLabel.leadingAnchor constraintEqualToAnchor:self.statusCard.leadingAnchor constant:16],[self.statusLabel.trailingAnchor constraintEqualToAnchor:self.statusCard.trailingAnchor constant:-16],[self.statusLabel.topAnchor constraintEqualToAnchor:self.statusCard.topAnchor constant:12],[self.statusLabel.bottomAnchor constraintEqualToAnchor:self.statusCard.bottomAnchor constant:-12]]];
    NSDictionary *headers=MediaPlaybackHeadersFromResult(self.result);for(NSString *key in headers)if([key.lowercaseString isEqual:@"user-agent"])self.web.customUserAgent=headers[key];
    self.configurationPage=[self.result[@"configurationPage"] boolValue];
    NSURL *configurationURL=self.resultURL;
    if(self.configurationPage){
        // host 为 nil（如 http:///path）时直接传给 containsObject: 会抛异常，先归一为空串。
        NSString *configurationHost=configurationURL.host.lowercaseString?:@"";
        if(![configurationURL.scheme isEqual:@"http"]||![@[@"127.0.0.1",@"localhost",@"::1"] containsObject:configurationHost]||!configurationURL.port||configurationURL.user.length||configurationURL.password.length){self.navigationItem.prompt=@"配置页地址无效";[self showStatusMessage:@"配置页地址无效，请检查来源配置后重试"];return;}
        // Install only this loopback service's normal login cookie, never a script bridge.
        // Do not gate the first load on the cookie-store install: WKHTTPCookieStore
        // setCookie completion is unreliable on an ephemeral store and can leave the
        // web view with a nil URL (smoke step 16d). The initial request already carries
        // the Cookie header (set in -refresh via MediaPlaybackHeadersFromResult), so
        // load immediately and install the cookie in the background for later navigations.
        NSString *cookie=nil;for(NSString *key in headers)if([key.lowercaseString isEqual:@"cookie"])cookie=headers[key];
        [self loadInitialPageAtURL:configurationURL cookie:cookie];
    }else{
        NSString *cookie=nil;for(NSString *key in headers)if([key.lowercaseString isEqual:@"cookie"])cookie=headers[key];
        [self loadInitialPageAtURL:configurationURL cookie:cookie];
    }
}
- (void)showTransientPrompt:(NSString *)message {
    self.navigationItem.prompt=message;
    NSUInteger gen=++self.promptGeneration;
    __weak typeof(self) weakSelf=self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),dispatch_get_main_queue(),^{MediaWebViewController *owner=weakSelf;if(!owner||owner.didClose||owner.promptGeneration!=gen)return;owner.navigationItem.prompt=nil;});
}
- (void)reloadThemeAppearance {
    self.overrideUserInterfaceStyle=HostSelectedInterfaceStyle();
    if(!self.isViewLoaded)return;
    self.view.backgroundColor=HostBackground();
    self.view.tintColor=HostAccent();
    self.webProgressView.progressTintColor=HostAccent();
    self.statusLabel.textColor=HostSecondaryText();
    if(self.statusCard)HostStyleGlassCard(self.statusCard,16);
}
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {[super traitCollectionDidChange:previousTraitCollection];if([self.traitCollection hasDifferentColorAppearanceComparedToTraitCollection:previousTraitCollection])[self reloadThemeAppearance];}
- (void)loadInitialPageAtURL:(NSURL *)url cookie:(NSString *)cookie {
    __weak typeof(self) weakSelf=self;__block BOOL started=NO;
    dispatch_block_t startLoading=^{MediaWebViewController *owner=weakSelf;if(!owner||owner.didClose||started)return;started=YES;[owner refresh];};
    if(!cookie.length){startLoading();return;}
    // Cookie-store writes normally finish quickly, but must not block the page
    // forever. The initial request also carries the source's Cookie header;
    // later requests can use the asynchronously installed WebKit cookie.
    [self installCookieHeader:cookie forURL:url completion:startLoading];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,1200*NSEC_PER_MSEC),dispatch_get_main_queue(),startLoading);
}
- (void)showStatusMessage:(NSString *)message {self.statusLabel.text=message?:@"";self.statusLabel.hidden=!message.length;self.statusCard.hidden=!message.length;}
- (void)installCookieHeader:(NSString *)cookie forURL:(NSURL *)url completion:(dispatch_block_t)completion {
    if(!url.host.length){if(completion)dispatch_async(dispatch_get_main_queue(),completion);return;}
    dispatch_group_t group=dispatch_group_create();
    for(NSString *part in [cookie componentsSeparatedByString:@";"]){NSRange equals=[part rangeOfString:@"="];if(equals.location==NSNotFound)continue;
        NSString *name=[[part substringToIndex:equals.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];NSString *value=[part substringFromIndex:equals.location+1];if(!name.length||[name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location!=NSNotFound||[value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location!=NSNotFound)continue;
        NSMutableDictionary *cookieProps=[@{NSHTTPCookieName:name,NSHTTPCookieValue:value,NSHTTPCookieDomain:url.host,NSHTTPCookiePath:@"/"} mutableCopy];
        if([url.scheme.lowercaseString isEqualToString:@"https"])cookieProps[NSHTTPCookieSecure]=@"TRUE";
        NSHTTPCookie *item=[NSHTTPCookie cookieWithProperties:cookieProps];
        if(item){dispatch_group_enter(group);[self.web.configuration.websiteDataStore.httpCookieStore setCookie:item completionHandler:^{dispatch_group_leave(group);}];}}
    dispatch_group_notify(group,dispatch_get_main_queue(),^{if(completion)completion();});
}
- (void)invalidateMediaResolution {self.mediaGeneration++;self.resolvingMedia=NO;self.nativeButton.enabled=YES;}
- (void)stopWebMediaPlayback {
    [self.web stopLoading];
    [self.web evaluateJavaScript:@"try{document.querySelectorAll('video,audio').forEach(function(e){e.muted=true;e.pause();e.removeAttribute('src');e.load();});}catch(e){}" completionHandler:nil];
    [self.web loadHTMLString:@"" baseURL:nil];
}
- (void)viewDidDisappear:(BOOL)animated {[super viewDidDisappear:animated];if(self.isMovingFromParentViewController||self.isBeingDismissed||self.navigationController.isBeingDismissed){BOOL wasClosed=self.didClose;self.didClose=YES;[self removeWebKVOIfNeeded];[self invalidateMediaResolution];[self stopWebMediaPlayback];self.onResolvedMedia=nil;self.onTryNativePlayback=nil;dispatch_block_t closeCallback=!wasClosed?self.onClose:nil;self.onClose=nil;if(closeCallback)closeCallback();}}
- (void)refresh {
    if(self.didClose)return;[self invalidateMediaResolution];
    NSURL *initialURL=self.resultURL;
    NSURL *targetURL=self.web.URL?:initialURL;
    if(!targetURL||!targetURL.scheme.length){[self.spinner stopAnimating];self.navigationItem.prompt=@"网页地址无效";[self showStatusMessage:@"网页地址无效，无法打开此页面"];return;}
    NSMutableURLRequest *request=[NSMutableURLRequest requestWithURL:targetURL cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:25];request.allHTTPHeaderFields=MediaPlaybackHeadersScopedToURL(MediaPlaybackHeadersFromResult(self.result),initialURL,targetURL);
    self.navigationItem.prompt=self.configurationPage?@"源配置 · 账号数据由此资源管理":@"网页播放 · 由当前来源提供";[self.spinner startAnimating];[self showStatusMessage:nil];[self.web loadRequest:request];
}
- (void)recordMediaEvent:(NSString *)event fields:(NSDictionary *)extra {
    if(self.configurationPage)return;
    NSMutableDictionary *fields=[@{@"correlation_id":self.correlationID?:@"",@"service_id":self.serviceID?:@"",@"playback_attempt_id":self.playbackAttemptID?:@"",@"request_generation":@(self.mediaGeneration)} mutableCopy];
    if(extra)[fields addEntriesFromDictionary:extra];
    [RuntimeDiagnostics.shared recordEvent:event category:@"playback" fields:fields];
}
- (void)tryNativePlayback {
    if(self.didClose||self.resolvingMedia)return;
    if(MediaWebIsOfficialWatchPageURL(self.resultURL)){self.navigationItem.prompt=@"请在官方网页播放器中观看";return;}
    if(!self.onResolvedMedia){if(self.onTryNativePlayback){self.didClose=YES;[self stopWebMediaPlayback];dispatch_block_t callback=self.onTryNativePlayback;self.onTryNativePlayback=nil;self.onClose=nil;[self dismissViewControllerAnimated:YES completion:callback];}return;}
    self.resolvingMedia=YES;self.nativeButton.enabled=NO;NSUInteger generation=++self.mediaGeneration;self.navigationItem.prompt=@"正在读取网页媒体地址…";
    [self recordMediaEvent:@"web_media_extraction_started" fields:nil];
    NSString *script=@"(function scan(w){try{for(const v of w.document.querySelectorAll('video,audio')){const s=v.currentSrc||v.src||(v.querySelector('source[src]')?v.querySelector('source[src]').src:'');if(/^https?:/i.test(s))return s;}for(const f of w.frames){const s=scan(f);if(s)return s;}}catch(e){}return ''; })(window)";
    __weak typeof(self) weakSelf=self;
    [self.web evaluateJavaScript:script completionHandler:^(id value,NSError *error){
        MediaWebViewController *owner=weakSelf;if(!owner||owner.didClose||owner.mediaGeneration!=generation)return;
        NSString *raw=[value isKindOfClass:NSString.class]?value:@"";NSURL *url=[NSURL URLWithString:raw];
        NSString *targetHost=url.host.lowercaseString?:@"",*pageHost=owner.web.URL.host.lowercaseString?:@"";
        BOOL targetLoopback=MediaWebHostIsLoopbackOrPrivate(targetHost);
        BOOL pageLoopback=MediaWebHostIsLoopbackOrPrivate(pageHost);
        if(error||raw.length>8192||![@[@"http",@"https"] containsObject:url.scheme.lowercaseString]||!url.host.length||url.user.length||url.password.length||(targetLoopback&&!pageLoopback)||[raw rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location!=NSNotFound){[owner recordMediaEvent:@"web_media_extraction_failed" fields:@{@"failure_stage":error?@"javascript_evaluation":@"no_valid_http_media",@"result_has_media_url":@(raw.length>0),@"error_domain":error.domain?:@"",@"error_code":@(error.code)}];owner.resolvingMedia=NO;owner.nativeButton.enabled=YES;owner.navigationItem.prompt=@"尚未取得可交给原生播放器的地址，请先在网页内开始播放";return;}
        NSURL *originalURL=owner.resultURL;
        NSURL *pageURL=owner.web.URL;
        NSDictionary *pageHeaders=MediaPlaybackHeadersScopedToURL(MediaPlaybackHeadersFromResult(owner.result),originalURL,pageURL);
        NSMutableDictionary *headers=[MediaPlaybackHeadersScopedToURL(pageHeaders,pageURL,url) mutableCopy];
        // Cookies are taken only from WebKit's domain/path/secure-matched store.
        for(NSString *key in headers.allKeys.copy)if([key.lowercaseString isEqual:@"cookie"])[headers removeObjectForKey:key];
        NSURLComponents *referer=[NSURLComponents componentsWithURL:pageURL resolvingAgainstBaseURL:NO];
        referer.user=nil;referer.password=nil;referer.query=nil;referer.fragment=nil;
        if(referer.URL.absoluteString.length){
            headers[@"Referer"]=referer.URL.absoluteString;
        }
        [owner.web.configuration.websiteDataStore.httpCookieStore getAllCookies:^(NSArray<NSHTTPCookie *> *cookies){dispatch_async(dispatch_get_main_queue(),^{
            MediaWebViewController *page=weakSelf;if(!page||page.didClose||page.mediaGeneration!=generation)return;
            NSMutableArray *matching=[NSMutableArray array];for(NSHTTPCookie *cookie in cookies){NSString *domain=cookie.domain.lowercaseString;BOOL subdomains=[domain hasPrefix:@"."];if(subdomains)domain=[domain substringFromIndex:1];BOOL host=[url.host.lowercaseString isEqual:domain]||(subdomains&&[url.host.lowercaseString hasSuffix:[@"." stringByAppendingString:domain]]);NSString *path=url.path.length?url.path:@"/";NSString *cp=cookie.path.length?cookie.path:@"/";BOOL pathMatch=[path isEqual:cp]||([path hasPrefix:cp]&&([cp hasSuffix:@"/"]||[path hasPrefix:[cp stringByAppendingString:@"/"]]));if(host&&pathMatch&&(!cookie.secure||[url.scheme.lowercaseString isEqual:@"https"])&&(!cookie.expiresDate||[cookie.expiresDate timeIntervalSinceNow]>0))[matching addObject:cookie];}
            [headers addEntriesFromDictionary:[NSHTTPCookie requestHeaderFieldsWithCookies:matching]];
            NSDictionary *resolved=@{@"url":raw,@"headers":headers,@"parse":@0,@"jx":@0,@"requiresWebPlayback":@NO};
            [page recordMediaEvent:@"web_media_native_handoff" fields:@{@"result_has_media_url":@YES,@"transport_host":url.host.lowercaseString?:@"",@"request_header_count":@(headers.count),@"matched_cookie_count":@(matching.count)}];page.didClose=YES;[page stopWebMediaPlayback];void (^callback)(NSDictionary *)=page.onResolvedMedia;page.onResolvedMedia=nil;page.onClose=nil;[page dismissViewControllerAnimated:YES completion:^{if(callback)callback(resolved);}];
        });}];
    }];
    // evaluateJavaScript 与 getAllCookies 均无超时：挂起时 resolvingMedia 恒为
    // YES、原生按钮永久禁用。15 秒后若同一代次仍未完成，直接失效本次解析，
    // 让迟到的回调因代次不匹配而丢弃，用户可重试。
    __weak typeof(self) weakTimeoutSelf=self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,15*NSEC_PER_SEC),dispatch_get_main_queue(),^{MediaWebViewController *owner=weakTimeoutSelf;if(!owner||owner.didClose||owner.mediaGeneration!=generation||!owner.resolvingMedia)return;[owner recordMediaEvent:@"web_media_extraction_timeout" fields:nil];[owner invalidateMediaResolution];owner.navigationItem.prompt=@"网页媒体读取超时，请重试";});
}
- (void)close {if(self.didClose)return;self.didClose=YES;[self stopWebMediaPlayback];dispatch_block_t callback=self.onClose;self.onClose=nil;[self dismissViewControllerAnimated:YES completion:callback];}
- (void)removeWebKVOIfNeeded {if(!self.observingWebKVO||!self.web)return;self.observingWebKVO=NO;@try{[self.web removeObserver:self forKeyPath:@"estimatedProgress"];[self.web removeObserver:self forKeyPath:@"title"];}@catch(NSException *e){NSLog(@"[CCTVHost] web KVO removal raised %@",e.name);}}
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {if(object==self.web){if([keyPath isEqualToString:@"estimatedProgress"]){float p=(float)self.web.estimatedProgress;self.webProgressView.hidden=(p>=1.0f);[self.webProgressView setProgress:MAX(0.12f,p) animated:YES];return;}if([keyPath isEqualToString:@"title"]){NSString *t=[self.web.title stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];if(t.length&&!self.title.length)self.title=t;return;}}[super observeValueForKeyPath:keyPath ofObject:object change:change context:context];}
- (void)dealloc {[self removeWebKVOIfNeeded];self.web.navigationDelegate=nil;[self.web stopLoading];}
- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)action decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    NSURL *url=action.request.URL;NSString *scheme=url.scheme.lowercaseString?:@"";BOOL allowed=[@[@"http",@"https",@"about"] containsObject:scheme];
    if(allowed && !self.configurationPage && ![@"about" isEqualToString:scheme]){
        NSString *targetHost=url.host.lowercaseString?:@"";
        NSString *originHost=self.resultURL.host.lowercaseString?:@"";
        BOOL targetLoopback=MediaWebHostIsLoopbackOrPrivate(targetHost);
        BOOL originLoopback=MediaWebHostIsLoopbackOrPrivate(originHost);
        if(targetLoopback && !originLoopback)allowed=NO;
    }
    if(self.configurationPage&&(action.targetFrame.isMainFrame||!action.targetFrame)){NSURL *base=self.resultURL;allowed=allowed&&base&&[url.scheme.lowercaseString isEqual:base.scheme.lowercaseString]&&[url.host.lowercaseString isEqual:base.host.lowercaseString]&&[(url.port?:@0) isEqual:(base.port?:@0)];if(!allowed)self.navigationItem.prompt=@"此操作需要离开源配置页，当前未打开";}
    decisionHandler(allowed?WKNavigationActionPolicyAllow:WKNavigationActionPolicyCancel);
    if(allowed && !action.targetFrame)[webView loadRequest:action.request];
}
- (void)webView:(WKWebView *)webView didStartProvisionalNavigation:(WKNavigation *)navigation {self.navigationGeneration++;[self.spinner startAnimating];self.webProgressView.hidden=NO;[self.webProgressView setProgress:0.35 animated:YES];[self showStatusMessage:nil];}
- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {NSUInteger navGen=++self.navigationGeneration;[self.spinner stopAnimating];[self.web.scrollView.refreshControl endRefreshing];[self.webProgressView setProgress:1.0 animated:YES];__weak typeof(self) weakSelf=self;dispatch_after(dispatch_time(DISPATCH_TIME_NOW,350*NSEC_PER_MSEC),dispatch_get_main_queue(),^{MediaWebViewController *owner=weakSelf;if(!owner||owner.didClose)return;if(owner.navigationGeneration!=navGen)return;owner.webProgressView.hidden=YES;owner.webProgressView.progress=0;});[self showStatusMessage:nil];}
- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {[self failed:error];}
- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {[self failed:error];}
- (void)failed:(NSError *)error {self.navigationGeneration++;[self.web.scrollView.refreshControl endRefreshing];if(error.code==NSURLErrorCancelled)return;[self.spinner stopAnimating];self.webProgressView.hidden=YES;self.webProgressView.progress=0;[self recordMediaEvent:@"web_media_navigation_failed" fields:@{@"failure_stage":@"web_navigation",@"error_domain":error.domain?:@"",@"error_code":@(error.code)}];self.navigationItem.prompt=error.localizedDescription;[self showStatusMessage:error.localizedDescription];}
@end
