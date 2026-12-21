import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Sources"


def _read(name: str) -> str:
    return (SOURCES / name).read_text(encoding="utf-8")


class WaveUI0ToUI3PolishTests(unittest.TestCase):
    def test_ui0_design_system_helpers_exported(self):
        hdr = _read("HostDesignSystem.h")
        impl = _read("HostDesignSystem.m")
        for sym in (
            "HostFontDisplay",
            "HostFontSection",
            "HostFontBody",
            "HostFontCaption",
            "HostFontMetric",
            "HostBottomFloatingInset",
            "HostConfigureScaledLabel",
        ):
            self.assertIn(sym, hdr, f"Missing {sym} in HostDesignSystem.h")
            self.assertIn(sym, impl, f"Missing {sym} in HostDesignSystem.m")

    def test_ui0_toast_and_skeleton_views_liquid_glass_compliant(self):
        for fname in ("HostToastHUD.h", "HostToastHUD.m", "HostSkeletonView.h", "HostSkeletonView.m"):
            path = SOURCES / fname
            self.assertTrue(path.exists(), f"Missing {fname}")
            src = path.read_text(encoding="utf-8")
            self.assertNotIn("UIBlurEffect", src)
            self.assertNotIn("@available(iOS 16", src)
        toast = _read("HostToastHUD.m")
        self.assertIn("HostMakeLiquidGlassView(", toast)
        self.assertIn("glass.contentView addSubview:", toast)
        self.assertIn('accessibilityIdentifier = @"host.toast.hud"', toast)
        self.assertIn("UIAccessibilityIsReduceMotionEnabled()", toast)
        skel = _read("HostSkeletonView.m")
        self.assertIn('accessibilityIdentifier = @"host.skeleton.view"', skel)
        self.assertIn("UIAccessibilityIsReduceMotionEnabled()", skel)
        self.assertIn("reloadThemeAppearance", skel)
        self.assertIn("traitCollectionDidChange:", skel)

    def test_ui1_tabbar_drawers_stats_hud_shortdrama_live_epg(self):
        tab_h = _read("HostTabBarController.h")
        tab_m = _read("HostTabBarController.m")
        self.assertIn("onReselectCurrentTab", tab_h)
        for token in ("activePillView", "onReselectCurrentTab", "reloadThemeAppearance", "traitCollectionDidChange:", "HostHapticSelection()"):
            self.assertIn(token, tab_m)

        for drawer_file in ("HostVODFullscreenDrawerViewController.m", "HostLiveOverlayDrawerViewController.m"):
            src = _read(drawer_file)
            self.assertNotIn("[UIFont systemFontOfSize:", src, f"Bare systemFontOfSize left in {drawer_file}")
            self.assertNotIn("[UIFont monospacedDigitSystemFontOfSize:", src)
            self.assertIn("UISwipeGestureRecognizerDirectionRight", src)
            self.assertIn("HostAnimateSpring(", src)
            self.assertIn("HostHapticSelection()", src)
            self.assertIn("accessibilityIdentifier =", src)

        stats_h = _read("HostPlayerStatsHUDView.h")
        stats_m = _read("HostPlayerStatsHUDView.m")
        self.assertIn("compactMode", stats_h)
        self.assertIn("reloadThemeAppearance", stats_h)
        self.assertIn("HostToastHUD", stats_m)
        self.assertIn("HostMonoCodeFont(", stats_m)
        self.assertIn('accessibilityIdentifier = @"host.player.stats.hud"', stats_m)
        self.assertIn("traitCollectionDidChange:", stats_m)

        sd = _read("ShortDramaVerticalFeedController.m")
        self.assertNotIn("[UIFont systemFontOfSize:", sd)
        self.assertIn("reloadThemeAppearance", sd)
        self.assertIn("traitCollectionDidChange:", sd)

        live_eng = _read("RootViewController+LiveEngine.m")
        self.assertIn('#import "HostToastHUD.h"', live_eng)
        self.assertIn("[HostToastHUD showText:text inView:self.playerBox];", live_eng)
        self.assertIn("HostHapticSelection();", live_eng)

        epg = _read("EPGViewController.m")
        self.assertIn("HostHapticSelection();", epg)
        self.assertIn("HostHapticImpactLight();", epg)

    def test_ui2_browse_episode_local_media_wiring(self):
        mb = _read("MediaBrowserViewController.m")
        self.assertIn('#import "HostSkeletonView.h"', mb)
        self.assertIn("HostSkeletonStylePosterGrid", mb)
        self.assertIn("[self.skeletonView reloadThemeAppearance];", mb)

        ep = _read("MediaEpisodeSelectionViewController.m")
        self.assertIn("HostApplyContinuousCorners(button,kHostRadiusChip);", ep)
        self.assertIn("HostHapticSelection();", ep)

        lm = _read("LocalMediaViewController.m")
        self.assertIn('#import "HostEmptyStateView.h"', lm)
        self.assertIn('#import "HostDLNACastManager.h"', lm)
        self.assertIn('#import "HostToastHUD.h"', lm)
        self.assertIn("self.tableView.backgroundView=self.emptyStateView;", lm)
        self.assertIn("HostDLNACastManager presentPickerFrom:", lm)
        self.assertIn("HostHapticImpactLight();", lm)

    def test_ui3_settings_services_import_logs_diagnostics_polish(self):
        settings = _read("SettingsViewController.m")
        self.assertIn('#import "HostToastHUD.h"', settings)
        self.assertIn("HostToastHUD showText:", settings)

        svc = _read("ServicesViewController.m")
        self.assertIn("HostHapticSelection();", svc)

        imp = _read("ResourceImportWorkflowViewController.m")
        self.assertIn("HostFontCaption()", imp)
        self.assertIn("HostApplyContinuousCorners(self.pasteAddressButton,kHostRadiusChip);", imp)

        logs = _read("LogCenterViewController.m")
        self.assertIn('#import "HostToastHUD.h"', logs)
        self.assertIn("HostHapticNotifySuccess();", logs)

        diag = _read("RuntimeDiagnosticsViewController.m")
        self.assertIn('#import "HostToastHUD.h"', diag)
        self.assertIn("HostToastHUD showText:", diag)

    def test_line_budgets_and_no_forbidden_apis(self):
        for path in sorted(SOURCES.glob("RootViewController*.m")):
            count = sum(1 for _ in path.open(encoding="utf-8"))
            self.assertLess(count, 1800, f"{path.name} exceeded 1800 lines: {count}")
        mpvc = SOURCES / "MediaPlaybackViewController.m"
        self.assertLess(sum(1 for _ in mpvc.open(encoding="utf-8")), 3100)

    def test_site_switch_skeleton_never_covers_header_or_sticks(self):
        mb = _read("MediaBrowserViewController.m")
        skel = mb.split("- (void)updateSkeletonOverlayVisible:(BOOL)visible {", 1)[1].split("\n@end", 1)[0]
        self.assertIn("insertSubview:self.skeletonView aboveSubview:self.grid", skel)
        self.assertNotIn("[self.view addSubview:self.skeletonView]", skel)
        self.assertIn("self.categoryScroll.bottomAnchor", skel)
        self.assertNotIn("self.skeletonView.topAnchor constraintEqualToAnchor:self.grid.topAnchor", skel)
        self.assertIn("!self.items.count && !self.homeResult", skel)
        self.assertIn("(self.loading || self.homeStatusLoading)", skel)

        load_home = mb.split("- (void)loadHome {", 1)[1].split("- (void)applyHomeResult:", 1)[0]
        net_tail = load_home.split("owner.readinessStageLabel.text=recommendationsUnavailable?", 1)[1]
        show_idx = net_tail.index("loading:NO];")
        restore_idx = net_tail.index("if(owner.pendingBrowseState){[owner restorePendingBrowseState];return;}")
        self.assertLess(show_idx, restore_idx)

        apply_home = mb.split("- (void)applyHomeResult:(NSDictionary *)result {", 1)[1].split("- (void)selectCategory:", 1)[0]
        self.assertIn("[self updateSkeletonOverlayVisible:NO];", apply_home)

        rebuild = mb.split("- (void)rebuildHomeModulesNow {", 1)[1].split("- (void)openGlobalSearchFromHome", 1)[0]
        self.assertIn("[self updateSkeletonOverlayVisible:(self.homeStatusLoading&&!self.items.count&&!self.homeResult)];", rebuild)

        restore = mb.split("- (void)restorePendingBrowseState {", 1)[1].split("- (void)openFavorites", 1)[0]
        self.assertIn("self.homeStatusLoading=NO;[self updateSkeletonOverlayVisible:NO];", restore)


if __name__ == "__main__":
    unittest.main()
