from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]


class GlobalThemeContracts(unittest.TestCase):
    def test_window_never_lays_out_in_the_opposite_theme(self):
        source = (ROOT / "Sources/HostTheme.h").read_text(encoding="utf-8")
        apply = source.split("static inline void HostApplyThemeToWindow", 1)[1].split("\n}", 1)[0]
        self.assertNotIn("overrideUserInterfaceStyle=opposite", apply)
        self.assertLess(apply.index("w.overrideUserInterfaceStyle=target"), apply.index("[w layoutIfNeeded]"))
        self.assertIn("HostRefreshAppearanceLayers(w)", apply)

    def test_theme_palette_has_persisted_system_light_and_dark_styles(self):
        theme = (ROOT / "Sources/HostTheme.h").read_text(encoding="utf-8")
        settings = (ROOT / "Sources/SettingsViewController.m").read_text(encoding="utf-8")
        app = (ROOT / "Sources/AppDelegate.m").read_text(encoding="utf-8")
        root = "\n".join((p.read_text(encoding="utf-8").split("\n- (BOOL)sessionHasContent;", 1)[0] if p.name.endswith(".h") else p.read_text(encoding="utf-8")) for p in ([ROOT / "Sources" / "RootViewController_Internal.h", *sorted((ROOT / "Sources").glob("RootViewController*.m"))]))

        self.assertIn('HostDarkThemePreferenceKey = @"hostDarkTheme"', theme)
        self.assertIn('HostThemeModePreferenceKey = @"hostThemeMode"', theme)
        self.assertIn('@[@"system",@"light",@"dark"]', theme)
        self.assertIn("HostSystemInterfaceStyle()==UIUserInterfaceStyleDark", theme)
        self.assertIn("UIUserInterfaceStyleDark", theme)
        self.assertIn("UIUserInterfaceStyleLight", theme)
        self.assertIn('initWithItems:@[@"系统",@"浅色",@"深色"]', settings)
        self.assertIn("setBool:dark forKey:HostDarkThemePreferenceKey", settings)
        self.assertIn("HostApplyThemeToWindow(window)", settings)
        self.assertIn("HostSelectedInterfaceStyle()", app)
        self.assertIn("HostThemeModePreferenceKey", root)

    def test_global_glass_surfaces_and_reduced_motion_are_shared(self):
        theme = (ROOT / "Sources/HostTheme.h").read_text(encoding="utf-8")
        theme_impl = (ROOT / "Sources/HostTheme.m").read_text(encoding="utf-8")
        backdrop = (ROOT / "Sources/HostGlassBackdropView.m").read_text(encoding="utf-8")
        app = (ROOT / "Sources/AppDelegate.m").read_text(encoding="utf-8")
        root = "\n".join((p.read_text(encoding="utf-8").split("\n- (BOOL)sessionHasContent;", 1)[0] if p.name.endswith(".h") else p.read_text(encoding="utf-8")) for p in ([ROOT / "Sources" / "RootViewController_Internal.h", *sorted((ROOT / "Sources").glob("RootViewController*.m"))]))
        self.assertIn("HostInstallGlassBackdrop(self.window)", app)
        self.assertIn("HostStyleGlassCard(cell.contentView,16)", root)
        feed = (ROOT / "Sources/MediaFeedView.m").read_text(encoding="utf-8")
        self.assertIn("HostNeutralSurface()", feed)
        self.assertIn("self.poster.layer.cornerRadius=14", feed)
        self.assertIn("HostBackground()", feed)
        self.assertIn("HostAnimateSelection", theme)
        self.assertIn("id association=objc_getAssociatedObject(view,&HostGlassEffectAssociationKey)", theme)
        self.assertIn("objc_setAssociatedObject(effectView,&HostGlassEffectAssociationKey,@YES", theme)
        self.assertNotIn("objc_setAssociatedObject(effectView,&HostGlassEffectAssociationKey,effectView", theme)
        self.assertIn("[association isKindOfClass:UIVisualEffectView.class]", theme)
        self.assertIn("HostInstallPressFeedback(button)", theme)
        self.assertIn("UIControlEventTouchDown", theme)
        navigation = (ROOT / "Sources/HostToolbar.h").read_text(encoding="utf-8")
        self.assertIn("HostNavigationItems", navigation)
        self.assertIn("initWithPrimaryAction:", navigation)
        self.assertNotIn("initWithCustomView:", navigation)
        self.assertIn("UIAccessibilityIsReduceMotionEnabled()", theme)
        self.assertIn("hasDifferentColorAppearanceComparedToTraitCollection", root)
        self.assertIn("HostRefreshAppearanceLayers(self.view.window)", root)
        self.assertIn("- (void)layoutSubviews", backdrop)
        self.assertIn("self.baseGradient.frame=bounds", backdrop)
        self.assertNotIn("CAConstraint", theme)
        self.assertIn("extern char HostAppearanceRefreshAssociationKey", theme)
        self.assertIn("char HostAppearanceRefreshAssociationKey", theme_impl)
        self.assertIn("char HostGlassEffectAssociationKey", theme_impl)

    def test_primary_pages_use_shared_dynamic_palette(self):
        pages = (
            "RootViewController.m",
            "MediaBrowserViewController.m",
            "MediaFeedView.m",
            "MediaPlaybackViewController.m",
            "MediaEpisodeSelectionViewController.m",
            "ServicesViewController.m",
            "PluginViewController.m",
            "ConfigCenterViewController.m",
            "SettingsViewController.m",
            "EPGViewController.m",
            "LogCenterViewController.m",
            "ServiceEditorViewController.m",
        )
        for name in pages:
            source = (ROOT / "Sources" / name).read_text(encoding="utf-8")
            with self.subTest(page=name):
                self.assertIn('#import "HostTheme.h"', source)
                self.assertIn("HostBackground()", source)

        services = (ROOT / "Sources/ServicesViewController.m").read_text(encoding="utf-8")
        # 运行中只代表会话活跃，不代表接口健康或能播：运行分组不用绿色成功底，改用共享卡片底。
        self.assertNotIn("HostSuccessSurface()", services)
        self.assertIn("c.backgroundColor = HostCard();", services)

    def test_video_canvas_remains_black_in_both_themes(self):
        playback = (ROOT / "Sources/MediaPlaybackViewController.m").read_text(encoding="utf-8")
        self.assertIn("self.videoView.backgroundColor=UIColor.blackColor", playback)
        self.assertIn("HostStyleGlassCard(self.controlPanel,18)", playback)


if __name__ == "__main__":
    unittest.main()
