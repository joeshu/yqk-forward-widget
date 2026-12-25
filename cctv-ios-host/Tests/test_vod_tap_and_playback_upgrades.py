import pathlib
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Sources"


def read_source(name: str) -> str:
    return (SOURCES / name).read_text(encoding="utf-8")


class VODTapAndPlaybackUpgradesTests(unittest.TestCase):
    def test_vod_home_tap_uses_effective_provider_and_resilient_section_matching(self):
        browser = read_source("MediaBrowserViewController.m")
        self.assertIn("- (NSString *)effectiveProviderID {", browser)
        self.assertIn("- (BOOL)isCurrentFeedSection:(NSDictionary *)section {", browser)
        self.assertIn("if(![sectionSourceID isEqualToString:currentSourceID])return NO;", browser)
        self.assertNotIn("if(!currentSourceID.length||![sectionSourceID isEqualToString:currentSourceID])return NO;", browser)
        self.assertIn("if(![owner isCurrentFeedSection:section])return;", browser)
        self.assertIn("if(![self isCurrentFeedSection:section])return;", browser)
        self.assertIn("NSString *effectiveProvider=[self effectiveProviderID];", browser)
        self.assertIn("UINavigationController *nav=self.navigationController?:self.parentViewController.navigationController;", browser)

    def test_media_feed_hero_cell_ignores_page_control_and_resolves_live_section(self):
        feed = read_source("MediaFeedView.m")
        self.assertIn("@interface MediaFeedHeroCell : UICollectionViewCell <UIGestureRecognizerDelegate>", feed)
        self.assertIn("tap.delegate=self;tap.cancelsTouchesInView=NO;", feed)
        self.assertIn("if([touch.view isDescendantOfView:self.pages])return NO;", feed)
        self.assertIn('if([MediaFeedString(candidate[@"kind"]) isEqual:@"hero"]){liveSection=candidate;break;}', feed)

    def test_site_switch_banner_and_one_tap_rollback_wired(self):
        browser = read_source("MediaBrowserViewController.m")
        self.assertIn("- (void)recordPreviousSiteForRollback {", browser)
        self.assertIn("- (void)updateSiteSwitchBannerTitle:(nullable NSString *)title loading:(BOOL)loading showRollback:(BOOL)showRollback {", browser)
        self.assertIn("- (void)rollbackToPreviousSite {", browser)
        self.assertIn('banner.accessibilityIdentifier = @"media-site-switch-banner";', browser)
        self.assertIn('rollback.accessibilityIdentifier = @"media-site-switch-rollback";', browser)
        self.assertIn("owner.siteSwitchInFlight=YES;", browser)
        self.assertIn("BOOL canRollback=owner.siteSwitchInFlight&&owner.previousSiteSource!=nil;", browser)

    def test_detail_page_has_health_badge_and_toast_feedback(self):
        browser = read_source("MediaBrowserViewController.m")
        self.assertIn("[MediaSourceHealthStore.shared averageLatencyForSourceID:sourceID]", browser)
        self.assertIn('[HostToastHUD showText:removed?@"已取消收藏":@"已加入收藏" inView:self.view];', browser)
        self.assertIn('[HostToastHUD showText:@"已复制片名" inView:self.view];', browser)

    def test_global_search_uses_skeleton_and_empty_state(self):
        search = read_source("MediaGlobalSearchViewController.m")
        self.assertIn('#import "HostSkeletonView.h"', search)
        self.assertIn("initWithStyle:HostSkeletonStyleListRows", search)
        self.assertIn('emptyStateViewWithTitle:@"未找到相关影片"', search)

    def test_mpv_pip_background_power_saving_and_low_power_handoff(self):
        mpv = read_source("MediaPlaybackMPVAdapter.m")
        self.assertIn("@property (atomic) BOOL pipBackgroundPowerSaving;", mpv)
        self.assertIn("self.pipBackgroundPowerSaving = YES;", mpv)
        self.assertIn("self.pipBackgroundPowerSaving = NO;", mpv)
        self.assertIn("int maxW = powerSave ? 854 : 1280;", mpv)
        self.assertIn("int maxH = powerSave ? 480 : 720;", mpv)

        pip_h = read_source("HostPictureInPictureCoordinator.h")
        pip_m = read_source("HostPictureInPictureCoordinator.m")
        settings = read_source("SettingsViewController.m")
        self.assertIn("+ (BOOL)preferLowPowerAVPlayerPiPEnabled;", pip_h)
        self.assertIn('cctv.preferLowPowerAVPlayerPiP.v1', pip_m)
        self.assertIn('cctv.preferLowPowerAVPlayerPiP.v1', settings)

    def test_live_zap_failure_skip_and_snapshot_crossfade_in_live_engine(self):
        live = read_source("RootViewController+LiveEngine.m")
        self.assertIn("- (void)recordLiveChannelFailureForID:(nullable NSString *)channelID {", live)
        self.assertIn("- (BOOL)isRecentlyFailedLiveChannelID:(nullable NSString *)channelID {", live)
        self.assertIn("- (void)captureLiveZapSnapshotIfPossible {", live)
        self.assertIn("- (void)dismissLiveZapSnapshotAnimated:(BOOL)animated {", live)
        self.assertIn('已跳过异常频道', live)

    def test_short_drama_persistent_2x_and_prebuffer_indicator(self):
        drama = read_source("ShortDramaVerticalFeedController.m")
        self.assertIn("- (void)showPersistentFeedback:(NSString *)text {", drama)
        self.assertIn('[self showPersistentFeedback:@"▶▶ 2.0× 倍速播放中"];', drama)
        self.assertIn('下集已预载', drama)

    def test_category_scroll_uses_exact_height_constraint_never_covering_feed(self):
        browser = read_source("MediaBrowserViewController.m")
        self.assertIn(
            "self.categoryScrollHeightConstraint=[self.categoryScroll.heightAnchor constraintEqualToConstant:0];",
            browser,
        )
        self.assertNotIn(
            "self.categoryScroll.heightAnchor constraintGreaterThanOrEqualToConstant:",
            browser,
        )
        self.assertIn("self.categoryScroll.clipsToBounds=YES;", browser)
        self.assertIn("- (CGFloat)categoryBarTargetHeight {", browser)
        self.assertIn(
            "self.categoryScroll.contentLayoutGuide.heightAnchor constraintEqualToAnchor:self.categoryScroll.frameLayoutGuide.heightAnchor",
            browser,
        )


if __name__ == "__main__":
    unittest.main()


class ScreenshotFallbackTests(unittest.TestCase):
    def test_screenshot_fallback_chain_and_feedback(self):
        root = pathlib.Path(__file__).resolve().parents[1]
        mpv = (root / "Sources" / "MediaPlaybackMPVAdapter.m").read_text()
        enh = (root / "Sources" / "MediaPlaybackViewController+Enhancements.m").read_text()
        plist = (root / "Resources" / "Info.plist").read_text()
        vod = (root / "Sources" / "MediaBrowserViewController.m").read_text()
        self.assertIn('"window", "subtitles"', mpv)
        self.assertIn('for (int mi = 0; mi < 3 && !img; mi++)', mpv)
        self.assertIn('recordFailureAs:@"screenshotToFile"', mpv)
        self.assertIn("当前播放引擎暂不支持截图", enh)
        self.assertIn('err.localizedDescription ?: @"截图失败"', enh)
        self.assertIn("sourceRect = CGRectMake", enh)
        self.assertIn("终点 B 需大于起点 A", enh)
        self.assertIn("NSPhotoLibraryAddUsageDescription", plist)
        self.assertIn("owner.siteSwitchInFlight=NO;[owner updateSiteSwitchBannerTitle:nil loading:NO showRollback:NO];owner.page=1;[owner loadListing:NO];", vod)
        self.assertIn("self.loading=NO;self.homeStatusLoading=NO;self.siteSwitchInFlight=NO;[self updateSiteSwitchBannerTitle:nil loading:NO showRollback:NO];", vod)
        self.assertIn("AVPlayerItemVideoOutput", enh)
        self.assertIn("UIImageWriteToSavedPhotosAlbum", enh)
        self.assertIn("截图已保存到相册", enh)
        coord = (root / "Sources" / "MediaPlaybackSettingsCoordinator.m").read_text()
        self.assertIn("if(mpv||owner.player.currentItem)", coord)
        self.assertIn("captureAndPresentScreenshotFromViewController:", coord)
        search = (root / "Sources" / "MediaGlobalSearchViewController.m").read_text()
        self.assertGreaterEqual(search.count("[self updateSearchBackdropState];"), 3)
        self.assertIn('media-site-switch-banner-top', vod)
        entry = (root / "JSPlugins" / "generic" / "entry.mjs").read_text()
        self.assertIn("weboxAesGcmEncrypt", entry)
        self.assertIn("weboxAesGcmDecrypt", entry)
        self.assertIn("hmac(algorithm,data,key,options={})", entry)
        self.assertIn("randomBytes(length,encoding='hex')", entry)
        self.assertIn("else if(options.bytes!==undefined)", entry)
        node_host = (root / "Plugins" / "node-plugin-host.cjs").read_text()
        self.assertIn("else if(options.bytes!==undefined)", node_host)
        self.assertIn("hmac(algorithm,data,key,options={})", node_host)
        self.assertIn("options.aad!=null", node_host)
        importer = (root / "Sources" / "MediaPackageImporter.m").read_text()
        self.assertIn("NSRange defLoc=[text rangeOfString:@\"WeBox\\\\s*\\\\.\\\\s*define\\\\s*\\\\(\"", importer)
