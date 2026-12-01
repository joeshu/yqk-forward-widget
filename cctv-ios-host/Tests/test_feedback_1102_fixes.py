"""Contract tests for CCTVHost 1.102 device-feedback 3-item fixes (2026-12-01).

Covers:
1(a) Resource page large header reads self.view.safeAreaInsets.top via
     HostStatusBarSafeTop (matching layoutCompactHeader) without relying solely
     on parent-pushed statusBarSafeInset.
1(b) Resource page JS rows show short "JS" badge (not truncated "javascript")
     and protocolBadge has UILayoutPriorityRequired horizontal compression
     resistance & hugging while keeping 1.98 trailing layout untouched.
2    CCTV group UDRM bitrate window widened from 200-2100 to 200-8000 while
     keeping CCTV-3/6/8 narrow 200-1200 window and contentid=2820180516001
     untouched, without calling switchToRateNumber:.
3    HostClearVideoOverlayGlassContainer clears stale orange catchup/timeshift
     background tint/corner/border on connecting and non-catchup infoLabel
     paths (and hides empty infoLabel), while keeping catchup/timeshift orange
     tint untouched.
"""

import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Sources"


def _read(name):
    return (SOURCES / name).read_text(encoding="utf-8")


class Feedback1102FixesContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.cc = _read("ConfigCenterViewController.m")
        cls.pb = _read("RootViewController+Playback.m")
        cls.epg = _read("RootViewController+EPG.m")
        cls.sm = _read("RootViewController+StreamMetrics.m")
        cls.lg_h = _read("HostLiquidGlass.h")
        cls.lg_m = _read("HostLiquidGlass.m")

    def test_task1a_resource_large_header_reads_own_safe_area_top(self):
        self.assertIn(
            "self.resourceHeaderTopConstraint.constant=HostStatusBarSafeTop(self.view,MAX(self.statusBarSafeInset,self.view.safeAreaInsets.top))+4;",
            self.cc,
        )
        # Compact header remains intact.
        self.assertIn(
            "top=HostStatusBarSafeTop(self.view,MAX(self.statusBarSafeInset,self.view.safeAreaInsets.top));",
            self.cc,
        )

    def test_task1b_js_badge_uses_short_js_label_with_required_compression_resistance(self):
        self.assertIn(
            "[self.protocolBadge setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];",
            self.cc,
        )
        self.assertIn('[rtLower isEqualToString:@"javascript"]?@"JS":', self.cc)
        self.assertIn('[rtLower isEqualToString:@"python"]?@"PY":', self.cc)
        self.assertIn("rawRuntime.length>4?[[rawRuntime substringToIndex:3] uppercaseString]", self.cc)

    def test_task2_cctv_bitrate_window_widened_to_200_8000_and_narrow_200_1200_preserved(self):
        start = self.pb.index("- (NSString *)authorizedUDRMURLForURL:")
        end = self.pb.index("- (void)playViaSDKURL:", start)
        body = self.pb[start:end]
        self.assertIn('kCNPlayerUDRMContentID = @"2820180516001"', body)
        self.assertIn('bWindow = narrowWindow ? @"200-1200" : @"200-8000";', body)
        self.assertNotIn('@"200-2100"', body)
        self.assertNotIn("switchToRateNumber:", self.pb)

    def test_task3_host_clear_video_overlay_glass_container_and_infolabel_reset(self):
        self.assertIn("FOUNDATION_EXTERN void HostClearVideoOverlayGlassContainer(UIView * _Nullable view);", self.lg_h)
        self.assertIn("void HostClearVideoOverlayGlassContainer(UIView * _Nullable view)", self.lg_m)
        self.assertIn("view.backgroundColor = nil;", self.lg_m)
        self.assertIn("view.layer.cornerRadius = 0;", self.lg_m)
        self.assertIn("view.layer.borderWidth = 0;", self.lg_m)
        self.assertIn("view.layer.borderColor = nil;", self.lg_m)

        # Connecting & non-catchup paths clear infoLabel and hide when empty.
        self.assertIn("HostClearVideoOverlayGlassContainer(self.infoLabel);\n    self.infoLabel.text = @\"\"; self.infoLabel.hidden = YES;", self.pb)
        self.assertIn("HostClearVideoOverlayGlassContainer(self.infoLabel);self.titleLabel.text=[NSString stringWithFormat:@\"%@ · 连接中\",title?:cid];self.titleLabel.hidden=NO;self.infoLabel.text=self.nativeRouteFallbackNotice.length?self.nativeRouteFallbackNotice:@\"\";self.infoLabel.hidden=!self.infoLabel.text.length;", self.pb)
        self.assertIn("HostClearVideoOverlayGlassContainer(self.infoLabel);self.titleLabel.text=[NSString stringWithFormat:@\"%@ · 连接中\",self.channelName];self.titleLabel.hidden=NO;self.infoLabel.text=@\"\";self.infoLabel.hidden=YES;", self.pb)
        # Catchup/timeshift orange tint calls remain preserved.
        self.assertGreaterEqual(
            self.pb.count("HostStyleVideoOverlayGlassContainerWithTint("),
            4,
        )

    def test_task3_f1_residual_stale_tint_sites_cleared(self):
        # returnToNativeLive exits timeshift without a later connecting or
        # first-frame clear, so it must clear the stale tint itself.
        start = self.pb.index("- (void)returnToNativeLive")
        end = self.pb.index("- (NSString *)activeAirPlayDeviceName", start)
        self.assertIn("HostClearVideoOverlayGlassContainer(self.infoLabel);", self.pb[start:end])
        # EPG timer writes live program text onto infoLabel (cached + network
        # paths, both guarded to non-timeshift only) — both must clear first.
        self.assertGreaterEqual(self.epg.count("HostClearVideoOverlayGlassContainer(self.infoLabel);"), 1)
        self.assertGreaterEqual(self.epg.count("HostClearVideoOverlayGlassContainer(weakSelf.infoLabel);"), 1)
        # Stall-recovery text in StreamMetrics must clear before writing.
        self.assertIn("HostClearVideoOverlayGlassContainer(self.infoLabel);", self.sm)
        self.assertIn('self.infoLabel.text=@"播放长时间未推进，正在尝试恢复。";', self.sm)
        # Catchup entry re-applies the orange tint after playRemote's clear.
        self.assertIn(
            "HostStyleVideoOverlayGlassContainerWithTint(self.infoLabel,kHostRadiusChip,[UIColor.systemOrangeColor colorWithAlphaComponent:0.32]);",
            self.epg,
        )


if __name__ == "__main__":
    unittest.main()
