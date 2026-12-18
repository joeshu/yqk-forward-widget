import hashlib
import json
import pathlib
import re
import unittest


SOURCE = pathlib.Path(__file__).resolve().parents[1] / "Sources" / "RootViewController.m"
TEXT = "\n".join((p.read_text(encoding="utf-8").split("\n- (BOOL)sessionHasContent;", 1)[0] if p.name.endswith(".h") else p.read_text(encoding="utf-8")) for p in ([SOURCE.parent / "RootViewController_Internal.h", *sorted(SOURCE.parent.glob("RootViewController*.m"))]))
PYHOST = (SOURCE.parent / "PyHost.m").read_text(encoding="utf-8")
PLUGIN = (SOURCE.parent / "PluginViewController.m").read_text(encoding="utf-8")
SETTINGS = (SOURCE.parent / "SettingsViewController.m").read_text(encoding="utf-8")
SERVICES = (SOURCE.parent / "ServicesViewController.m").read_text(encoding="utf-8")
EPG = (SOURCE.parent / "EPGViewController.m").read_text(encoding="utf-8")
CONFIG = (SOURCE.parent / "ConfigCenterViewController.m").read_text(encoding="utf-8")
SERVICE_UI = (SOURCE.parent / "ServicesViewController.m").read_text(encoding="utf-8")
REDACTOR = (SOURCE.parent / "HostLogRedactor.m").read_text(encoding="utf-8")


def method_body(signature):
    # 413 分支的类扩展里有前向声明（"- (void)foo;"），TEXT.index 会先命中
    # 声明而非实现；跳过以 ";" 结尾的声明，找到以 "{" 开头的实现。
    start = 0
    while True:
        start = TEXT.index(signature, start)
        after = TEXT[start + len(signature):].lstrip()
        if ";" not in TEXT[start + len(signature):TEXT.index("{", start)]:
            break
        start += len(signature)
    opening = TEXT.index("{", start)
    depth = 0
    for index in range(opening, len(TEXT)):
        if TEXT[index] == "{":
            depth += 1
        elif TEXT[index] == "}":
            depth -= 1
            if depth == 0:
                return TEXT[opening + 1:index]
    raise AssertionError(f"unterminated Objective-C method: {signature}")


class RootViewControllerSourceContracts(unittest.TestCase):
    def test_native_metadata_preload_survives_selection_until_channel_match(self):
        selection = method_body("- (void)playChannel:")
        startup = method_body("- (void)playViaSDK:")
        self.assertNotIn("[self.nativePreloader cancel]", selection)
        self.assertLess(startup.index("takeChannel:cid"), startup.index("[self.nativePreloader cancel]"))

    def test_subscription_refresh_is_source_owned_and_replaces_stale_entries(self):
        body = method_body("- (BOOL)installPlaylist:")
        self.assertIn("stableURLKey:", body)
        self.assertIn('existing[@"subscriptionSources"]', body)
        self.assertIn("[owners removeObject:sourceKey]", body)
        self.assertIn("subscriptionSources", body)
        self.assertIn('urlIndexes[stable]', body)

    def test_delete_removes_only_source_owned_channels_and_invalidates_fetch(self):
        body = method_body("- (void)removeSubscriptionSource:")
        self.assertIn("[sources removeObject:sourceKey]", body)
        self.assertIn("if (!sources.count) continue", body)
        self.assertIn("self.allChannels = kept", body)
        delete_block = TEXT[TEXT.index('actionWithTitle:@"删除"'):TEXT.index('actionWithTitle:@"取消"', TEXT.index('actionWithTitle:@"删除"'))]
        self.assertIn("subscriptionRequestVersions", delete_block)
        self.assertIn("removeSubscriptionSource:", delete_block)

    def test_subscription_response_is_version_guarded(self):
        body = method_body("- (void)fetchSubscription:")
        self.assertIn("requestVersion", body)
        self.assertIn("!= requestVersion", body)
        self.assertIn("if(self.subscriptionTasks[sourceKey])", body)
        self.assertNotIn("[self.subscriptionTasks[sourceKey] cancel]", body)
        self.assertNotIn("components.query=nil", method_body("- (NSString *)stableURLKey:"))

    def test_playback_waits_for_starting_service_http_readiness(self):
        start = method_body("- (void)startRemoteChannel:")
        self.assertIn("continueRemotePlaybackForURL:u service:service generation:generation", start)
        self.assertNotIn("stateError=[NSError errorWithDomain:@\"CCTVHostService\" code:3", start)
        readiness = method_body("- (void)continueRemotePlaybackForURL:(NSString *)u service:(NSDictionary *)service generation:(NSUInteger)generation {")
        self.assertIn("isStartingServiceIdentifier:service[@\"id\"]", readiness)
        self.assertIn("readinessForURL:[NSURL URLWithString:u] service:service", readiness)
        self.assertIn('isEqualToString:@"python"]?[PyHost startupErrorForServiceIdentifier:', readiness)
        self.assertIn("startupErrorForServiceIdentifier:service[@\"id\"]", readiness)

    def test_subscription_page_supports_per_source_refresh_and_real_last_success(self):
        self.assertIn("onRefreshProfile", CONFIG)
        self.assertIn("刷新此订阅", CONFIG)
        self.assertIn("updatedAt", method_body("- (NSArray *)configurationProfiles"))
        self.assertIn("最近成功", CONFIG)
        self.assertIn("confirmRemoveProfile", CONFIG)
        self.assertIn("其他订阅源共同提供的频道会保留", CONFIG)

    def test_epg_cache_rejects_future_timestamps(self):
        body = method_body("- (void)loadEPGCache")
        self.assertRegex(body, r"ts\s*<=\s*now")
        self.assertRegex(body, r"now\s*-\s*ts\s*<\s*6\s*\*\s*3600")

    def test_now_next_uses_cache_and_rejects_stale_playback_callback(self):
        body = method_body("- (void)refreshNowNext") + method_body("- (void)refreshOfficialNowNext")
        self.assertIn("NSDictionary *cached = self.epgCache[cid]", body)
        self.assertIn("epgGeneration != weakSelf.playbackGeneration", body)
        self.assertIn("![weakSelf.channelID isEqualToString:cid]", body)

    def test_panda_official_feed_is_grouped_but_not_claimed_verified(self):
        import json
        channels = json.loads((SOURCE.parents[1] / "Resources" / "channels.json").read_text(encoding="utf-8"))
        matches = [c for c in channels if c["id"] == "ipanda-live"]
        self.assertEqual(len(matches), 1)
        self.assertEqual(matches[0]["group"], "熊猫")
        self.assertFalse(matches[0]["verified"])
        self.assertIn("not a specific camera", matches[0]["validationStatus"])
        self.assertIn("@\"熊猫\"", TEXT)

    def test_epg_cache_path_uses_valid_objc_message_expression(self):
        body = method_body("- (NSString *)epgCachePath")
        self.assertIn("NSSearchPathForDirectoriesInDomains(NSCachesDirectory", body)
        self.assertNotIn(".firstObject];", body)

    def test_retry_is_bound_to_current_generation_and_playback_type(self):
        body = method_body("- (void)player:(id)player playbackFailed:")
        self.assertIn("generation != self.playbackGeneration", body)
        self.assertIn("BOOL remotePlayback = self.avPlayer != nil", body)
        self.assertIn("if (remotePlayback)", body)
        self.assertIn("playSelectedNativeRouteOrChannel", body)
        self.assertIn("self.playbackGeneration += 1", method_body("- (void)startRemoteChannel:"))

    def test_sdk_failure_exhaustion_falls_back_to_untried_subscription_source(self):
        # SDK 2 次重连耗尽后改走未试过的同名订阅源（AVPlayer），而不是直接判死刑。
        failed = method_body("- (void)player:(id)player playbackFailed:")
        self.assertIn("nextUntriedAlternateChannel", failed)
        self.assertIn("startRemoteChannel:alternate", failed)
        alternate = method_body("- (NSDictionary *)nextUntriedAlternateChannel")
        self.assertIn("remoteAttemptedURLs.count>=4", alternate)
        self.assertIn("disabledSubscriptions", alternate)
        self.assertIn("subscriptionSources", alternate)
        self.assertIn("nextUntriedAlternateChannel", method_body("- (void)tryAlternateSource"))

    def test_playback_failure_shows_redacted_error_detail(self):
        failure = TEXT[TEXT.rindex("- (void)displayNativePlaybackFailure:"):]
        self.assertIn("HostLogRedactor redactText:error.localizedDescription", failure)

    def test_sdk_entries_reset_attempted_remote_urls_for_new_channel(self):
        # 换台进 SDK 时清空上个频道的已试地址集，否则残留满 4 条会误拦回退。
        for signature in ("- (void)playViaSDKURL:", "- (void)playViaSDK:"):
            self.assertIn("[self.remoteAttemptedURLs removeAllObjects]", method_body(signature))

    def test_timeshift_rejection_reports_the_specific_reason(self):
        # 时移拒绝要报具体原因：控制器 completion 的 error.localizedDescription
        # 原样透传给 failNativeTransition（无描述时才用兜底文案）。
        seek = method_body("- (void)seekNativeStart:")
        self.assertIn("requestSeekToStart:", seek)
        self.assertIn("error.localizedDescription", seek)
        self.assertIn("failNativeTransition:", seek)
        timeshift = (SOURCE.parent / "NativeTimeshiftSession.h").read_text(encoding="utf-8")
        self.assertIn("CCTVHostTimeshiftErrorInvalidRange", timeshift)
        self.assertIn("CCTVHostTimeshiftErrorUnsupportedPlayer", timeshift)
        self.assertIn("error:(NSError **)error", timeshift)

    def test_remote_command_action_returns_handler_status(self):
        # MPRemoteCommand 的 action 只接受返回 MPRemoteCommandHandlerStatus
        # 或带 completion handler 的签名；void 无参方法会在 addTarget 时抛
        # NSInternalInconsistencyException（“Unsupported action method
        # signature”），导致启动即崩溃（edc19569 的 ui-preview 崩溃报告）。
        setup = method_body("- (void)setupRemoteCommands")
        self.assertIn("[PlaybackCoordinator shared]", setup)
        coordinator = (SOURCE.parent / "PlaybackCoordinator.m").read_text()
        self.assertIn("- (MPRemoteCommandHandlerStatus)handlePlay:", coordinator)
        self.assertIn("- (MPRemoteCommandHandlerStatus)handlePause:", coordinator)
        self.assertIn("[self.currentSession sessionPlay]", coordinator)
        self.assertIn("[self.currentSession sessionPause]", coordinator)
        self.assertIn("[commands.togglePlayPauseCommand addTarget:self action:@selector(handleTogglePlayPause:)]", coordinator)
        self.assertIn("- (MPRemoteCommandHandlerStatus)handleTogglePlayPause:", coordinator)

    def test_sdk_callbacks_go_through_session_delegate(self):
        session = (SOURCE.parent / "CNPlayerSessionDelegate.m").read_text(encoding="utf-8")
        self.assertIn("isCurrentSession", session)
        self.assertIn("_sessionID == owner.nativeSessionID", session)
        self.assertIn("authFailed:", session)
        url = method_body("- (void)playViaSDKURL:")
        sdk = method_body("- (void)playViaSDK:")
        self.assertIn("beginNativeSession", url)
        self.assertIn("beginNativeSession", sdk)
        self.assertNotIn("args:@[url,self,options]", url)
        self.assertNotIn("args:@[cid,self,options]", sdk)
        self.assertNotIn('[inst setValue:self forKey:@"delegate"]', sdk)
        stop = method_body("- (void)stopPlayback")
        self.assertIn("self.nativeSessionDelegate=nil", stop)
        self.assertIn("self.nativeSessionID++", stop)

    def test_remote_failure_recovery_is_bounded_and_deduplicates_player_callbacks(self):
        body = method_body("- (void)recoverRemoteFailureForItem:")
        self.assertIn("self.remoteRetryCount<1", body)
        self.assertIn("self.remoteFailureRecoveryPending", body)
        self.assertIn("generation!=self.playbackGeneration", body)
        self.assertIn("item!=self.avPlayer.currentItem", body)

    def test_first_frame_watchdog_ignores_terminal_playback_failures(self):
        body = method_body("- (void)startRemoteURL:")
        guard = body.index("item.status==AVPlayerItemStatusFailed")
        self.assertLess(guard, body.index('recordEvent:@"playback_first_frame_timeout"'))
        self.assertIn("!w.remotePlaybackWanted", body)
        self.assertIn("[self recoverRemoteFailureForItem:n.object error:e]", method_body("- (void)avItemFailed:"))
        self.assertIn("[self recoverRemoteFailureForItem:item error:item.error]", method_body("- (void)observeValueForKeyPath:"))

    def test_remote_channel_reselection_restarts_after_failed_source(self):
        body = method_body("- (void)selectChannel:")
        self.assertIn("self.remotePlaybackWanted || self.playbackReadiness", body)
        self.assertNotIn("(self.avPlayer || self.playbackReadiness)", body)

    def test_media_and_resource_tabs_reuse_page_state(self):
        self.assertIn("self.tabPages[@2]", TEXT)
        self.assertIn("self.tabPages[@3]", TEXT)
        self.assertIn("self.tabPages[@4]", TEXT)
        self.assertIn("[page refreshSources]", TEXT)
        self.assertIn("for(NSDictionary *candidate in updated)if([candidate[@\"id\"] isEqual:self.source[@\"id\"]])", (SOURCE.parent / "MediaBrowserViewController.m").read_text(encoding="utf-8"))

    def test_last_bottom_tab_is_restored_without_automatic_channel_refresh(self):
        startup = method_body("- (void)viewDidAppear:")
        select = method_body("- (void)selectBottomTab:")
        tap = method_body("- (void)bottomTabTapped:")
        self.assertIn('cctv.lastBottomTab.v1', TEXT)
        self.assertIn('cctv.manualStartupLoadingMigration.v1', TEXT)
        self.assertIn('[preferences setBool:NO forKey:@"resumeLastChannel"]', TEXT)
        self.assertIn('self.initialTabRestorePending', startup)
        self.assertIn('self.restoringLastTab=YES', startup)
        self.assertIn('setInteger:self.activeTab forKey:@"cctv.lastBottomTab.v1"', select)
        self.assertIn('self.userInitiatedTabSelection&&!self.restoringLastTab', select)
        self.assertIn('self.userInitiatedTabSelection=YES', tap)

    def test_bottom_tabs_open_service_directory_and_settings_pages(self):
        self.assertIn('- (void)buildBottomBar', TEXT)
        self.assertIn('[w openServicesPage]', TEXT)
        self.assertIn('[self makeSettingsPage]', TEXT)
        self.assertIn('ServicesViewController *page', TEXT)
        self.assertIn('[weakSelf openPluginPage]', TEXT)
        self.assertIn('SettingsViewController *page', TEXT)

    def test_channel_rows_resolve_each_station_to_a_bundled_logo(self):
        channels = json.loads((SOURCE.parents[1] / "Resources" / "channels.json").read_text(encoding="utf-8"))
        assets = SOURCE.parents[1] / "Resources" / "Assets.xcassets"
        logo_digests = set()
        for channel in channels:
            image_set = assets / f"ChannelLogo_{channel['id']}.imageset"
            self.assertTrue((image_set / "logo.png").is_file(), channel["id"])
            logo_digests.add(hashlib.sha256((image_set / "logo.png").read_bytes()).digest())
            manifest = json.loads((image_set / "Contents.json").read_text(encoding="utf-8"))
            self.assertEqual(manifest["images"][0]["filename"], "logo.png", channel["id"])
            self.assertEqual(manifest["images"][0]["idiom"], "universal", channel["id"])
            self.assertEqual(manifest["images"][0]["scale"], "2x", channel["id"])
        self.assertEqual(len(logo_digests), len(channels), "each built-in channel needs its own image asset")
        self.assertIn('UIImage imageNamed:[@"ChannelLogo_" stringByAppendingString:identifier]', TEXT)
        self.assertIn('logo.image=CCTVChannelLogoImage(ch)', TEXT)
        self.assertIn('cell.imageView.image=CCTVChannelLogoImage(ch)', TEXT)

    def test_live_pages_scroll_under_top_and_bottom_overlays(self):
        layout_start = TEXT.rindex("- (void)viewDidLayoutSubviews {")
        layout_end = TEXT.index("- (void)traitCollectionDidChange:", layout_start)
        layout = TEXT[layout_start:layout_end]
        self.assertIn('CGRect frame=CGRectMake(0,0,w,MAX(0,contentBottom))', layout)
        self.assertIn('CCTVApplyImmersiveScrollGeometry(self.channelGrid,frame,catalogInsets)', layout)
        self.assertIn('CGRectMake(0,playerTop,w,ph)', layout)
        self.assertIn('BOOL expandedLive=[self isExpandedLivePlayerVisible]', layout)
        # Step 3：展开直播的唯一判定收敛到 isExpandedLivePlayerVisible。
        self.assertIn('- (BOOL)isExpandedLivePlayerVisible {', TEXT)
        self.assertIn('return !self.fullscreen && [self hasVisibleExpandedLivePlayer]', TEXT)
        self.assertIn('CGFloat capsuleRowHeight=expandedLive?52:0', layout)
        self.assertIn('tabContentInset=MAX(8,height-tabY+8)', layout)
        self.assertIn('MAX(0,contentBottom-pageTop)', layout)
        self.assertNotIn('height-safe.bottom-152', layout)
        self.assertIn('self.tableView.contentInset=UIEdgeInsetsMake(0,0,tableBottomInset,0)', CONFIG)

    def test_expanded_live_player_hides_opaque_header_and_keeps_search_reachable(self):
        expanded_start = TEXT.index('- (BOOL)hasVisibleExpandedLivePlayer {')
        expanded = TEXT[expanded_start:TEXT.index('\n}', expanded_start)]
        navigation = method_body('- (void)configureCatalogNavigation {')
        menu = method_body('- (UIMenu *)catalogMenu')
        search_start = TEXT.index('- (void)showCatalogSearch {')
        search = TEXT[search_start:TEXT.index('\n}', search_start)]
        status = method_body('- (UIStatusBarStyle)preferredStatusBarStyle')
        self.assertIn('self.navigationController setNavigationBarHidden:hideNavigation animated:NO', navigation)
        self.assertIn('BOOL expandedLive=[self isExpandedLivePlayerVisible]', navigation)
        self.assertIn('[self setNeedsStatusBarAppearanceUpdate]', navigation)
        self.assertIn('self.currentRemoteURL', expanded)
        self.assertIn('identifier:@"channel.catalog.search"', menu)
        self.assertIn('[w showCatalogSearch]', menu)
        self.assertIn('owner.searchController.searchBar.text=owner.query', search)
        self.assertIn('UIStatusBarStyleLightContent', status)
        self.assertIn('expanded channel playback keeps the capsule row in the safe area above the 16:9 player',
                      (SOURCE.parents[1] / 'Tests' / 'UISmoke' / 'SmokeDriver.m').read_text())

    def test_service_directory_applies_safe_area_only_once(self):
        self.assertIn('self.table.contentInsetAdjustmentBehavior=UIScrollViewContentInsetAdjustmentNever', SERVICE_UI)
        self.assertIn('[self.table.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor]', SERVICE_UI)
        self.assertIn('[self.table.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor]', SERVICE_UI)

    def test_live_page_actions_float_at_lower_right_and_follow_selected_channel(self):
        navigation = method_body("- (void)configureCatalogNavigation")
        group_menu = method_body("- (void)showGroupMenu")
        self.assertIn("BOOL expandedLive", navigation)
        self.assertIn("self.channelName", navigation)
        self.assertIn('self.navigationItem.rightBarButtonItems=nil', navigation)
        self.assertIn('self.navigationItem.leftBarButtonItem=nil', navigation)
        self.assertIn('channel.catalog.floating-controls', TEXT)
        self.assertIn('AVRoutePickerView *catalogFloatingAirPlayPicker', TEXT)
        self.assertIn('self.catalogFloatingControls.hidden=!catalog', TEXT)
        self.assertIn('tabY-controlsHeight-12', TEXT)
        self.assertIn('channel.catalog.layout.toggle', TEXT)
        self.assertIn('频道分组 · %@', TEXT)
        self.assertIn('播放信息', TEXT)
        self.assertIn("self.groupControl.numberOfSegments", group_menu)
        self.assertIn("selected:isSel", group_menu)

    def test_player_failures_stop_loading_and_offer_manual_retry(self):
        failure = TEXT[TEXT.rindex("- (void)displayNativePlaybackFailure:"):]
        retry = method_body("- (void)togglePlayPause")
        self.assertIn("[self.spinner stopAnimating]", failure)
        self.assertIn("[self endPlaybackPriority]", failure)
        self.assertIn('setTitle:@"重试"', failure)
        self.assertIn("self.nativePlaybackFailed", retry)
        self.assertIn("self.remotePlaybackFailed", retry)
        self.assertIn("displayNativePlaybackFailure:@\"频道调度失败\"", method_body("- (void)player:(id)player vdnRequestFailed:"))

    def test_settings_preferences_are_wired_to_real_playback_behavior(self):
        for key in ['resumeLastChannel','rememberLastChannel','autoLoadEPG','allowBackgroundAudio','autoPiP']:
            self.assertIn('@"' + key + '"', TEXT)
            self.assertIn('@"' + key + '"', SETTINGS)
        self.assertIn('CCTVBoolPreference(@"resumeLastChannel",NO)', TEXT)
        self.assertIn('@"key":@"resumeLastChannel", @"icon":@"arrow.counterclockwise", @"default":@NO', SETTINGS)

    def test_services_directory_shows_live_status_and_opens_detail(self):
        self.assertIn('isRunningServiceIdentifier', SERVICES)
        self.assertIn('每个服务可独立启停', SERVICES)
        self.assertIn('onToggleService', SERVICES)
        self.assertIn('ServiceDetailViewController', SERVICES)
        self.assertIn('ServiceStore', SERVICES)

    def test_service_lifecycle_is_scoped_to_service_identifier(self):
        starter = method_body('- (BOOL)startService:')
        toggler = method_body('- (void)changeService:')
        self.assertIn('startScriptAtPath:[ServiceStore scriptPath:service] identifier:serviceID', starter)
        self.assertIn('stopServiceIdentifier:serviceID', toggler)
        self.assertNotIn('stopWithError', toggler)
        self.assertIn('端口 %ld 正由', starter)

    def test_service_log_handlers_are_released_after_failed_start_or_confirmed_stop(self):
        cleanup = method_body('- (void)clearServiceLogHandlers:')
        for runtime in ('PyHost', 'NodePluginRuntime.shared', 'JSPluginRuntime.shared'):
            self.assertIn(f'[{runtime} setLogHandler:nil forServiceIdentifier:identifier]', cleanup)
        starter = method_body('- (BOOL)startService:')
        stopped = method_body('- (void)completeServiceStopForIdentifier:')
        self.assertIn('[self clearServiceLogHandlers:serviceID]', starter)
        self.assertIn('[self clearServiceLogHandlers:serviceID]', stopped)

    def test_plugin_and_settings_pages_use_safe_area_cards_and_live_status(self):
        self.assertIn('UIScrollView', PLUGIN)
        self.assertIn('PyHostRuntimeStateDidChangeNotification', PLUGIN)
        self.assertNotIn('NSTimer', PLUGIN)
        self.assertIn('isRunningServiceIdentifier:@"builtin-ysp"', PLUGIN)
        self.assertIn('UITableViewStyleInsetGrouped', SETTINGS)
        self.assertIn('epg-cache.json', SETTINGS)

    def test_service_views_use_change_notifications_and_separate_runtime_from_health(self):
        config=(SOURCE.parent / "ConfigCenterViewController.m").read_text(encoding="utf-8")
        self.assertIn("PyHostRuntimeStateDidChangeNotification", SERVICES)
        self.assertIn("PyHostRuntimeStateDidChangeNotification", config)
        self.assertNotIn("NSTimer", SERVICES)
        self.assertNotIn("NSTimer", config)
        self.assertIn("runtimeStatusDescription", PYHOST)
        self.assertIn("HTTP 健康状态未知", SERVICES)
        self.assertIn("健康检查通过", SERVICES)
        self.assertIn("ServiceProbeRedirectGuard", SERVICES)
        self.assertIn("completionHandler(nil)", SERVICES)
        self.assertIn("invalidateAndCancel", SERVICES)

    def test_epg_refresh_pauses_for_background_and_rejects_old_completion(self):
        self.assertIn("UIApplicationDidEnterBackgroundNotification", EPG)
        self.assertIn("UIApplicationWillEnterForegroundNotification", EPG)
        self.assertIn("[self cancelPageRequest]", EPG)
        self.assertIn("self.requestGeneration++", EPG)
        self.assertIn("applicationState!=UIApplicationStateActive", EPG)
        background=method_body("- (void)onBackground")
        foreground=method_body("- (void)onForeground")
        self.assertIn("setPaused:YES", background)
        self.assertIn("officialEPGRequestGeneration++", background)
        self.assertIn("[self.epgTask cancel]", background)
        self.assertIn("setPaused:playbackPriority", foreground)
        self.assertIn("playbackPriority", foreground)
        self.assertIn("requestGeneration!=weakSelf.officialEPGRequestGeneration", method_body("- (void)refreshOfficialNowNext"))

    def test_epg_page_supports_pull_to_refresh_and_grouped_cards(self):
        self.assertIn('UITableViewStyleInsetGrouped', EPG)
        self.assertIn('UIRefreshControl', EPG)
        self.assertIn('endRefreshing', EPG)

    def test_logs_redact_secrets_before_persistence(self):
        self.assertIn("HostLogRedactor redactText:msg", TEXT)
        plugin=(SOURCE.parent / "PluginLogStore.m").read_text(encoding="utf-8")
        self.assertIn('HostLogRedactor redactText:text?:@""', plugin)
        self.assertIn('appendText:line toPath:path', plugin)
        self.assertIn('safeText:text', plugin)
        self.assertIn("HostLogRedactor redactText:text", plugin)
        self.assertIn("HostLogRedactor redactText:content", plugin)
        self.assertIn("HostLogRedactor redactText:stored", TEXT)
        self.assertIn("HostLogRedactor redactText:text?:@\"\"", TEXT)
        for secret in ("authorization", "cookie", "access[_-]?token", "password", "(?:live|movie|series)", "Bearer"):
            self.assertIn(secret, REDACTOR)
        smoke=(SOURCE.parents[1] / "Tests" / "UISmoke" / "SmokeDriver.m").read_text(encoding="utf-8")
        self.assertIn("diagnostic logs redact URL credentials", smoke)

    def test_stable_url_key_rejects_bad_m3u_without_uncaught_exception(self):
        body = method_body("- (NSString *)stableURLKey:")
        self.assertIn('isKindOfClass:NSString.class', body)
        self.assertIn('@catch (NSException *exception)', body)
        self.assertIn('urlString.length > 8192', body)
        self.assertIn('isEqualToString:@"http"', body)
        self.assertIn('isEqualToString:@"https"', body)
        self.assertIn('skippedInvalidURLs++', method_body('- (BOOL)installPlaylist:'))

    def test_channel_search_and_route_fallback_use_safe_identity(self):
        self.assertIn('containsString:query', TEXT)
        self.assertNotIn('![[[channel[@"name"]', TEXT)
        self.assertIn('CCTVRouteGroupKey(channel)', TEXT)
        self.assertIn('tvg-id:', TEXT)
        self.assertNotIn('self.altSources[c.name]', TEXT)

    def test_service_profiles_report_per_service_runtime_state(self):
        self.assertIn('runtimeStatusDescriptionForServiceIdentifier:service[@"id"]', TEXT)
        self.assertIn('runtimeStatusDescriptionForServiceIdentifier:', PYHOST)

    def test_playback_diagnostics_snapshot_and_epg_date_selection_are_stable(self):
        playback=(SOURCE.parent / "PlaybackInfoViewController.m").read_text(encoding="utf-8")
        self.assertIn('snapshotRows', playback)
        self.assertNotIn('self.rowsProvider()[ip.row]', playback)
        self.assertIn('NSString *previous=', EPG)

    def test_javascript_start_timeout_keeps_owner_until_ordered_stop(self):
        runtime=(SOURCE.parent / "JSPluginRuntime.m").read_text(encoding="utf-8")
        self.assertIn('if(failedStart)', runtime)
        self.assertIn('ordered stop', runtime)
        self.assertIn('self.sessionRuntimes[session]==runtime', runtime)

    def test_node_session_status_distinguishes_confirmed_from_unresolved(self):
        node=(SOURCE.parent / "NodePluginRuntime.m").read_text(encoding="utf-8")
        self.assertIn('confirmedSessions', node)
        self.assertIn('uncertainSessions', node)
        self.assertIn('Reserve before I/O', node)
        self.assertIn('isManagedServiceIdentifier', PYHOST)
        self.assertIn('Node 操作超时；会话结果未知', node)
        self.assertIn('managedServiceIdentifiers', PYHOST)
        self.assertIn('启停结果待确认', SERVICES)
        self.assertIn('isManagedServiceIdentifier:self.service', SERVICES)

    def test_global_stop_includes_sessions_with_unconfirmed_start_replies(self):
        self.assertIn('NodePluginRuntime.shared.managedServiceIdentifiers', PYHOST)
        self.assertIn('JSPluginRuntime.shared.managedServiceIdentifiers', PYHOST)

    def test_m3u_parser_catches_invalid_url_lines(self):
        parser = (SOURCE.parent / "M3UParser.m").read_text(encoding="utf-8")
        self.assertIn('@catch (NSException *exception)', parser)
        self.assertIn('pendingName = nil; pendingLogo = nil; pendingEPGID = nil; pendingTVGName = nil; catchupMode=nil;catchupSource=nil;catchupDays=0;tvgShift=0;[pendingHeaders removeAllObjects]; return;', parser)
        self.assertIn('ch.tvgName = pendingTVGName', parser)
        self.assertIn('ch.headers = pendingHeaders.copy', parser)

    def test_live_player_has_category_channel_program_and_route_panels(self):
        self.assertIn('initWithItems:@[@"分类",@"频道",@"节目",@"线路"]', TEXT)
        self.assertIn('if(index==0)v=[self categoryPanel]', TEXT)
        self.assertIn('else if(index==2)v=[self epgPageForChannel:', TEXT)
        self.assertIn('else if(index==3)v=[self routesPanel]', TEXT)
        routes = method_body('- (CCTVPlaybackListPanelController *)routesPanel')
        self.assertIn('自动选择', routes)
        self.assertIn('displaySafeSourceURL:', routes)
        self.assertIn('点按切换', routes)

    def test_cctv_selected_route_uses_sdk_url_entry_and_stays_selected_on_retry(self):
        body=method_body('- (void)playChannel:')
        self.assertLess(body.index('URLForRoute:route error:'), body.index('[self stopPlayback]'))
        self.assertLess(body.index('showNativeRouteError:'), body.index('self.playbackGeneration += 1'))
        self.assertIn('restoreDefault:', body)
        self.assertNotIn('getVDNConfig_CDNLive_DefaultCDNInfo', body)
        self.assertIn('playViaSDKURL:selectedURL channelID:cid', body)
        self.assertIn('playViaSDK:cid title:self.channelName', body)
        retry=method_body('- (void)togglePlayPause')
        self.assertIn('route:self.requestedNativeRoute', retry)
        direct=method_body('- (void)playViaSDKURL:')
        self.assertIn('playLIVEWithUrl:delegate:configOptions:', direct)
        self.assertIn('kOptURLChannelIDForStats:cid', direct)
        self.assertIn('kOptUserID', direct)
        self.assertIn('保留线路选择，不回退自动', direct)
        self.assertIn('自选地址 %@', TEXT)
        self.assertIn('SDK 报告节点', TEXT)
        self.assertIn('playSelectedNativeRouteOrChannel', method_body('- (void)player:(id)player playbackFailed:'))
        self.assertNotIn('armCicadaFallback', TEXT)
        self.assertIn('generation!=owner.playbackGeneration',body)
        self.assertIn('HLSRouteProbe',body)
        self.assertIn('nativePlainRoute',body)
        self.assertIn('[self.nativeRouteProbe cancel]',method_body('- (void)stopPlayback'))
        self.assertIn('self.nativePlainRouteActive?0:1',method_body('- (void)startRemoteChannel:'))

    def test_builtin_cctv_channel_ids_exist_in_bundled_cnplayer_config(self):
        channels=json.loads((SOURCE.parents[1]/"Resources"/"channels.json").read_text(encoding="utf-8"))
        sdk=json.loads((SOURCE.parents[1]/"Frameworks"/"CNPlayerSDK.framework"/"CNLiveConfig_V2th.json").read_text(encoding="utf-8"))
        sdk_ids={row.get("channel") for row in sdk.get("client_config",{}).get("channel_info",[]) if isinstance(row,dict)}
        missing=[row.get("id") for row in channels if not row.get("remoteURL") and row.get("id") not in sdk_ids]
        self.assertEqual([],missing,f"built-in SDK channel IDs missing from the bundled CNPlayer config: {missing}")

    def test_cctv1_udrm_routes_are_never_sent_to_plain_avplayer_probe(self):
        channels=json.loads((SOURCE.parents[1]/"Resources"/"channels.json").read_text(encoding="utf-8"))
        sdk=json.loads((SOURCE.parents[1]/"Frameworks"/"CNPlayerSDK.framework"/"CNLiveConfig_V2th.json").read_text(encoding="utf-8"))
        cctv1=next(row for row in channels if row.get("id")=="cctv1")
        sdk_cctv1=next(row for row in sdk["client_config"]["channel_info"] if row.get("channel")=="cctv1")
        self.assertEqual("1",sdk_cctv1.get("drm"))
        self.assertTrue(all("/udrm" in route.get("url","").lower() for route in cctv1.get("routes",[])))
        self.assertIn('return [path containsString:@"/udrm"]||[query containsString:@"udrm"]',TEXT)
        playback=method_body("- (void)playChannel:")
        self.assertLess(playback.index("if(CCTVRouteRequiresSDK(route))"),playback.index("self.nativeRouteProbe=[HLSRouteProbe new]"))
        self.assertIn("[self playViaSDKURL:selectedURL channelID:cid title:self.channelName]",playback)

    def test_sdk_channel_failures_keep_safe_channel_and_node_diagnostics(self):
        selection=method_body('- (void)selectChannel:')
        startup=method_body('- (void)playViaSDK:')
        failure=method_body('- (void)displayNativePlaybackFailure:(NSString *)stage error:(NSError *)error {')
        self.assertIn('selectionFields[@"sdk_channel_id"]',selection)
        self.assertIn('startFields[@"sdk_channel_id"]',startup)
        self.assertIn('failureFields[@"sdk_channel_id"]',failure)
        self.assertIn('failureFields[@"sdk_reported_node"]',failure)
        self.assertIn('[self.channelGrid reloadData];[self.table reloadData];',failure)
        self.assertIn('if(![ProfileStore isHTTP:cid]&&cid.length<=128)',startup)
        self.assertIn('if(![ProfileStore isHTTP:self.channelID]',failure)

    def test_native_stop_restores_startup_buffer_before_reusing_sdk_wrapper(self):
        stop=method_body('- (void)stopPlayback {')
        self.assertLess(stop.index('[self.nativeStartupTuner restore]'),stop.index('self.nativeStartupTuner=nil'))
        self.assertLess(stop.index('[self.nativeStartupTuner restore]'),stop.index('[self call:previous sel:@"stop"]'))

    def test_sdk_auto_uses_official_license_defaults_and_requires_explicit_acceptance(self):
        setup=method_body('- (void)setupSDK {')
        self.assertIn('[CNPlayer startPlayerSDK_Options:[CNPlayer defaultOptions]]',setup)
        self.assertNotIn('configSDK_CICADA_UDRMUrl:',setup)
        self.assertNotIn('kLicenseUrl',TEXT)
        startup=method_body('- (void)playViaSDK:')
        self.assertIn('if(![accepted isKindOfClass:NSNumber.class]||![accepted boolValue])',startup)
        self.assertIn('self.currentPlayer=nil;self.sdkPlayer=nil;self.sdkPlayerUsed=NO',startup)
        terminal=startup[startup.index('if(!inst||![accepted isKindOfClass:NSNumber.class]||![accepted boolValue])'):]
        self.assertLess(terminal.index('self.currentPlayer=nil;self.sdkPlayer=nil;self.sdkPlayerUsed=NO'),terminal.index('displayNativePlaybackFailure:'))
        self.assertLess(terminal.index('[self guardedSetValue:nil forKey:@"delegate" onObject:inst]'),terminal.index('[self call:inst sel:@"stop"]'))

    def test_player_toolbar_uses_real_airplay_picker_and_keeps_channel_logos_stable(self):
        self.assertIn('AVRoutePickerView *catalogFloatingAirPlayPicker', TEXT)
        self.assertIn('catalogFloatingAirPlayPicker.accessibilityIdentifier=@"channel.catalog.airplay"', TEXT)
        self.assertIn('loadPlayerChannelLogoAfterFirstFrame', TEXT)
        body = method_body('- (void)loadLogo:')
        self.assertIn('HostImageLoader shared] loadURL:url intoImageView:iv', body)
        self.assertIn('@interface CCTVChannelListCell : UITableViewCell', TEXT)
        self.assertIn('CGRectMake(12,MAX(4,(height-36)/2),56,36)', TEXT)
        self.assertIn('CGFloat titleHeight=MIN(height,ceil(self.textLabel.font.lineHeight))', TEXT)
        self.assertIn('w-safe.right-60),overlayTop+8,48,27', TEXT)
        self.assertNotIn('playbackPriorityUntil', body)

    def test_epg_debug_info_reports_subscription_match_fields_without_credentials(self):
        epg=(SOURCE.parent / "EPGViewController.m").read_text(encoding="utf-8")
        profile=(SOURCE.parent / "ProfileStore.m").read_text(encoding="utf-8")
        self.assertIn('M3U tvg-id', epg)
        self.assertIn('M3U tvg-name', epg)
        self.assertIn('channel[@"tvgName"]', profile)
        self.assertIn('匹配依据', epg)
        self.assertIn('所选日期', epg)
        safe = epg[epg.index('- (NSString *)safeSourceDescription'):epg.index('- (void)showSourceInfo')]
        self.assertIn('components.query=nil', safe)
        self.assertIn('components.password=nil', safe)
        route_url = method_body('- (NSString *)displaySafeSourceURL:')
        self.assertIn('components.query=nil', route_url)
        self.assertIn('components.password=nil', route_url)

    def test_catalog_supports_grid_and_list_and_routes_remain_long_press(self):
        self.assertIn('self.table.rowHeight = UITableViewAutomaticDimension', TEXT)
        self.assertIn('self.table.estimatedRowHeight = 66', TEXT)
        self.assertIn('self.table.sectionHeaderTopPadding = 0', TEXT)
        self.assertIn('channel.list', TEXT)
        self.assertIn('cell.accessibilityHint=@"轻点播放，长按选择线路与节目单"', TEXT)
        self.assertIn('cell.accessoryType=UITableViewCellAccessoryDisclosureIndicator', TEXT)
        self.assertIn('return (NSInteger)self.shownChannels.count;', TEXT)
        self.assertIn('channel.grid', TEXT)
        self.assertIn('channelGridMode', TEXT)
        self.assertIn('self.gridMode?@"list.bullet":@"square.grid.2x2"', TEXT)
        self.assertIn('self.gridMode?@"切换列表布局":@"切换网格布局"', TEXT)
        self.assertIn('- (void)toggleCatalogLayout', TEXT)
        self.assertIn('cctv.channelGridColumns.v1', TEXT)
        self.assertIn('self.gridColumns=gridColumns==3?3:4', TEXT)
        self.assertIn('- (void)toggleCatalogColumns', TEXT)
        self.assertIn('channel.grid.columns.toggle', TEXT)
        self.assertNotIn('width>=900?5', TEXT)
        self.assertIn('selected?HostAccent():HostBorder()', TEXT)
        self.assertIn('cell.accessibilityValue=[self telemetryAccessibilityValueForChannel:ch selected:selected]', TEXT)
        self.assertIn('cell.accessibilityValue=[self telemetryAccessibilityValueForChannel:ch selected:playing]', TEXT)
        self.assertIn('当前频道，播放失败，可重试', TEXT)
        self.assertIn('self.subscriptionCatalog?@"刷新播放列表":@"刷新当前列表"', TEXT)
        self.assertIn('contextMenuConfigurationForItemAtIndexPath', TEXT)
        self.assertIn('onLongPress:', TEXT)

    def test_video_text_overlays_hide_after_first_render(self):
        # 首帧后隐藏文字浮层；回看/时移中除外（infoLabel 保留距直播指示）。
        body = method_body('- (void)player:(id)player statEvent:')
        self.assertIn('if(!self.nativeTimeShiftActive){self.titleLabel.hidden=YES;self.infoLabel.hidden=YES;}', body)

    def test_ios_plugin_uses_bounded_startup_resources(self):
        self.assertIn('@"--cache-mb",@"32"', TEXT)
        self.assertIn('@"--links-per-device",@"2"', TEXT)
        self.assertIn('stable-playback', TEXT)

    def test_favorites_filter_remains_available(self):
        self.assertIn('self.favoritesOnly', TEXT)
        self.assertIn('if (favoritesOnly) {', TEXT)

    def test_adjacent_channel_switching_wraps_within_visible_list(self):
        body = method_body('- (void)playAdjacentChannel:(NSInteger)direction {')
        self.assertIn('self.shownChannels', body)
        self.assertIn('current==NSNotFound?0', body)
        self.assertIn('selectChannel:self.shownChannels[next]', body)
        self.assertIn('self.shownChannels.count', body)
        more = method_body('- (void)showMorePlaybackActions')
        self.assertIn('onPrevChannel', more)
        self.assertIn('onNextChannel', more)
        self.assertIn('playAdjacentChannel:-1', more)
        self.assertIn('playAdjacentChannel:1', more)

    def test_remote_next_previous_track_return_handler_status(self):
        self.assertIn('- (MPRemoteCommandHandlerStatus)stepToNextChannelForRemoteCommand:', TEXT)
        self.assertIn('- (MPRemoteCommandHandlerStatus)stepToPreviousChannelForRemoteCommand:', TEXT)
        nxt = method_body('- (MPRemoteCommandHandlerStatus)stepToNextChannelForRemoteCommand:(MPRemoteCommandEvent *)event {')
        prev = method_body('- (MPRemoteCommandHandlerStatus)stepToPreviousChannelForRemoteCommand:(MPRemoteCommandEvent *)event {')
        self.assertIn('step:1', nxt)
        self.assertIn('step:-1', prev)
        coordinator = (SOURCE.parent / "PlaybackCoordinator.m").read_text()
        self.assertIn('nextTrackCommand addTarget:self', coordinator)
        self.assertIn('previousTrackCommand addTarget:self', coordinator)
        self.assertIn('sessionStep:direction', coordinator)

    def test_failed_playback_offers_alternate_source_retry(self):
        body = method_body('- (void)retryPlaybackWithAlternateSource {')
        self.assertIn('tryAlternateSource', body)
        self.assertIn('playChannel:channel route:next', body)
        self.assertIn('routes.firstObject', body)
        more = method_body('- (void)showMorePlaybackActions')
        self.assertIn('onRetryAlternate', more)
        self.assertIn('retryPlaybackWithAlternateSource', more)
        self.assertIn('self.nativePlaybackFailed||self.remotePlaybackFailed', more)
        failure = method_body('- (void)displayNativePlaybackFailure:(NSString *)stage error:(NSError *)error {')
        self.assertIn('self.controlBar.hidden=NO', failure)
        self.assertIn('showPlaybackFailureOverlayWithMessage:', failure)

    def test_channel_sort_by_name_keeps_favorites_first(self):
        self.assertIn('channelSortMode', TEXT)
        self.assertIn('cctv.channelSortMode.v1', TEXT)
        self.assertIn('localizedCaseInsensitiveCompare', TEXT)
        self.assertIn('self.channelSortMode==1', TEXT)
        menu = method_body('- (UIMenu *)catalogMenu')
        self.assertIn('按名称排序', menu)
        self.assertIn('按默认顺序排列', menu)

    def test_return_to_playing_scrolls_catalog_to_current_channel(self):
        body = method_body('- (void)scrollCatalogToPlayingChannel {')
        self.assertIn('indexPathForChannelID:self.channelID', body)
        self.assertIn('scrollToRowAtIndexPath:ip', body)
        self.assertIn('scrollToItemAtIndexPath:', body)
        menu = method_body('- (UIMenu *)catalogMenu')
        self.assertIn('scrollCatalogToPlayingChannel', menu)

    def test_favorite_manager_offers_clear_all(self):
        body = method_body('- (void)showFavoriteManager')
        self.assertIn('清空收藏', body)
        self.assertIn('UIAlertActionStyleDestructive', body)
        self.assertIn('[self.favorites removeAllObjects]', body)

    def test_epg_program_reminder_is_stored_and_scheduled_before_start(self):
        epg = (SOURCE.parent / "EPGViewController.m").read_text(encoding="utf-8")
        self.assertIn('UNUserNotificationCenter', epg)
        self.assertIn('cctv.epgReminders.v1', epg)
        self.assertIn('reminderKeyForProgram:', epg)
        self.assertIn('start-300', epg)
        self.assertIn('removePendingNotificationRequestsWithIdentifiers', epg)
        toggle = epg[epg.index('- (void)toggleReminderForProgram:'):]
        self.assertIn('requestAuthorizationWithOptions', toggle)
        self.assertIn('UNTimeIntervalNotificationTrigger', toggle)
        self.assertIn('开播前 5 分钟提醒', toggle)
        select = epg[epg.index('didSelectRowAtIndexPath'):]
        self.assertIn('toggleReminderForProgram:program', select)
        self.assertIn('已预约', epg)

    def test_epg_date_overflow_uses_menu_instead_of_squeezed_segments(self):
        epg = (SOURCE.parent / "EPGViewController.m").read_text(encoding="utf-8")
        self.assertIn('dateMenuButton', epg)
        self.assertIn('self.dateKeys.count>5', epg)
        self.assertIn('self.dates.hidden=overflow', epg)
        self.assertIn('showsMenuAsPrimaryAction=YES', epg)

    def test_epg_search_filters_programs_by_title(self):
        epg = (SOURCE.parent / "EPGViewController.m").read_text(encoding="utf-8")
        self.assertIn('UISearchController', epg)
        self.assertIn('updateSearchResultsForSearchController:', epg)
        self.assertIn('self.searchQuery=query', epg)
        self.assertIn('searchController.searchBar.searchTextField.markedTextRange', epg)
        self.assertIn('搜索本页节目', epg)

    def test_epg_jump_to_live_program_scrolls_to_current_row(self):
        epg = (SOURCE.parent / "EPGViewController.m").read_text(encoding="utf-8")
        self.assertIn('正在播', epg)
        self.assertIn('scrollToLiveProgram', epg)
        self.assertIn('scrollToCurrentProgramAnimated:', epg)
        self.assertIn('scrollToRowAtIndexPath:', epg)


if __name__ == "__main__":
    unittest.main()
