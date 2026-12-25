import pathlib
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Sources"


def _read(name: str) -> str:
    return (SOURCES / name).read_text(encoding="utf-8")


class CCTVAndChannelsModernizationTests(unittest.TestCase):
    NEW_UI_FILES = [
        "HostChannelGroupPillBar.h",
        "HostChannelGroupPillBar.m",
        "HostInlineChannelSearchBar.h",
        "HostInlineChannelSearchBar.m",
        "HostLiveMiniPlayerBar.h",
        "HostLiveMiniPlayerBar.m",
        "HostChannelSpeedTester.h",
        "HostChannelSpeedTester.m",
        "RootViewController+CatalogModernUI.h",
        "RootViewController+CatalogModernUI.m",
    ]

    def test_new_component_files_exist_and_obey_modern_ui_hygiene(self):
        for fname in self.NEW_UI_FILES:
            path = SOURCES / fname
            self.assertTrue(path.exists(), f"missing {fname}")
            text = path.read_text(encoding="utf-8")
            self.assertNotIn("UIBlurEffect", text, f"{fname} must not use UIBlurEffect")
            self.assertNotIn("UIAlertControllerStyleActionSheet", text, f"{fname} must use HostGlassActionSheetViewController")
            self.assertNotIn("@available(iOS 16", text, f"{fname} must support iOS 15+")
            self.assertNotIn("CoreImage", text, f"{fname} must not link CoreImage (breaks simulator smoke target)")

    def test_line_budgets_preserved(self):
        for path in sorted(SOURCES.glob("RootViewController*.m")):
            line_count = len(path.read_text(encoding="utf-8").splitlines())
            self.assertLess(line_count, 1800, f"{path.name} exceeded 1800 lines ({line_count})")
        mpvc = len(_read("MediaPlaybackViewController.m").splitlines())
        self.assertLess(mpvc, 3100, f"MediaPlaybackViewController.m exceeded 3100 lines ({mpvc})")

    def test_wave1_pill_bar_inline_search_and_mini_player_wired(self):
        root_m = _read("RootViewController.m")
        self.assertIn('#import "RootViewController+CatalogModernUI.h"', root_m)
        self.assertIn("[self installModernCatalogUI];", root_m)
        self.assertIn("[self layoutModernCatalogChromeWithTop:top width:w height:height safe:safe tabY:tabY catalog:catalog expandedLive:expandedLive contentY:&contentY];", root_m)
        self.assertIn("[self bringModernCatalogChromeToFront];", root_m)
        self.assertIn("[self reloadModernCatalogThemeAppearance];", root_m)
        # Preserve contract line for groupControl
        self.assertIn("self.groupControl.frame=CGRectMake(12,y+6,w-24,segmentHeight)", root_m)

        pill_m = _read("HostChannelGroupPillBar.m")
        self.assertIn("channel.group.pillbar", pill_m)
        self.assertIn("onSelectGroup", pill_m)
        self.assertIn("onClearFilterTag", pill_m)

        search_m = _read("HostInlineChannelSearchBar.m")
        self.assertIn("channel.inline.searchbar", search_m)
        self.assertIn("cctv.channelInlineSearchHistory.v1", search_m)
        self.assertIn("onQueryChanged", search_m)

        mini_m = _read("HostLiveMiniPlayerBar.m")
        self.assertIn("channel.live.mini-player", mini_m)
        self.assertIn("onSwipeChannelDelta", mini_m)
        self.assertIn("onExpandPlayer", mini_m)

    def test_wave2_hierarchical_menu_and_route_button_in_control_bar(self):
        root_m = _read("RootViewController.m")
        self.assertIn("@[self.playPauseBtn, self.muteBtn, self.routeBtn, self.fullscreenBtn, self.moreBtn]", root_m)
        self.assertIn('self.playbackQualityBadgeBtn.accessibilityIdentifier = @"player.control.info";', root_m)

        catalog_m = _read("RootViewController+Catalog.m")
        self.assertIn("显示与排序", catalog_m)
        self.assertIn("工具与订阅", catalog_m)
        self.assertIn("channel.catalog.search", catalog_m)
        self.assertIn("channel.grid.columns.toggle", catalog_m)
        self.assertIn("togglePinnedForChannelID:", catalog_m)
        self.assertIn("startBatchSpeedTestForCurrentGroup", catalog_m)
        self.assertIn("captureLivePlaybackScreenshot", catalog_m)

    def test_wave3_grid_card_badges_epg_progress_and_2_3_4_columns(self):
        catalog_m = _read("RootViewController+Catalog.m")
        self.assertIn("channel.card.fav-badge", catalog_m)
        self.assertIn("channel.card.pin-badge", catalog_m)
        self.assertIn("UIAccessibilityIsReduceMotionEnabled", catalog_m)
        self.assertIn("waveform.circle.fill", catalog_m)
        self.assertIn("preferred=(self.gridColumns==2||self.gridColumns==3)?self.gridColumns:4;", catalog_m)
        self.assertIn("setCatalogGridColumns:", _read("RootViewController+CatalogModernUI.m"))

    def test_wave4_pinned_store_speed_tester_and_live_screenshot(self):
        store_h = _read("HostLibraryStore.h")
        store_m = _read("HostLibraryStore.m")
        self.assertIn("pinnedChannels", store_h)
        self.assertIn("cctv.pinnedChannels.v1", store_m)

        speed_m = _read("HostChannelSpeedTester.m")
        self.assertIn("HostMemoryBudgetCoordinator", speed_m)
        self.assertIn("bytes=0-0", speed_m)

        drawer_h = _read("HostLiveOverlayDrawerViewController.h")
        drawer_m = _read("HostLiveOverlayDrawerViewController.m")
        live_engine_m = _read("RootViewController+LiveEngine.m")
        self.assertIn("onCaptureScreenshot", drawer_h)
        self.assertIn("live.drawer.screenshot", drawer_m)
        self.assertIn("drawer.onCaptureScreenshot", live_engine_m)

        modern_m = _read("RootViewController+CatalogModernUI.m")
        self.assertIn("CGBitmapContextCreate", modern_m)
        self.assertIn("HostGlassActionSheetViewController", modern_m)
        self.assertIn("captureLivePlaybackScreenshot", modern_m)

    def test_mpv_screenshot_raw_via_command_ret(self):
        mpv_m = _read("MediaPlaybackMPVAdapter.m")
        self.assertIn('dlsym(dl, "mpv_command_ret")', mpv_m)
        self.assertIn('dlsym(dl, "mpv_free_node_contents")', mpv_m)
        self.assertIn('"screenshot-raw"', mpv_m)
        self.assertIn("CCTVImageFromMPVScreenshotNode", mpv_m)
        self.assertIn("CGDataProviderCreateWithCFData", mpv_m)


if __name__ == "__main__":
    unittest.main()
