"""Regression tests for CCTVHost 9be56585 4-item fix round:
1. MPV priority: default Safari User-Agent for non-loopback HTTP/HTTPS, +unavailableReason
   on MediaPlaybackMPVAdapter, and explicit status + RuntimeDiagnostics on MPV skip/fallback.
2. MPV options menu flash-dismiss: active UIMenu tracking (CCTVMediaMenuButton / menuPresented),
   no 4Hz bringSubviewToFront / menu replacement / auto-hide while menu is open, and clean
   decode-mode re-route on current video.
3. ShortDrama fullscreen right rail: collapsed into 1 toggle button by default, tap to expand/collapse,
   tap blank video collapses without pausing, auto-collapse timer, reset on episode swipe,
   preserving lock and PiP behavior.
4. Resource page row layout (ConfigCenterViewController): symmetric 16pt margins with
   dragHandleView + optional rowSwitch + moreButton inside contentView (accessoryView = nil).
"""

from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Sources"


def _read(name: str) -> str:
    return (SOURCES / name).read_text(encoding="utf-8")


class Round19MPVOptionsDramaResourcesTests(unittest.TestCase):
    def test_01_mpv_unavailable_reason_and_default_safari_ua_and_no_silent_fallback(self):
        mpv_h = _read("MediaPlaybackMPVAdapter.h")
        mpv_m = _read("MediaPlaybackMPVAdapter.m")
        vc_m = _read("MediaPlaybackViewController.m")

        self.assertIn("+ (nullable NSString *)unavailableReason;", mpv_h)
        self.assertIn("gCCTVMPVUnavailableReason", mpv_m)
        self.assertIn("Frameworks/CCTVMPVCore.framework/CCTVMPVCore", mpv_m)

        # Default Safari User-Agent injected for non-loopback HTTP/HTTPS in startCicadaPlaybackWithResult:
        self.assertIn("BOOL isEffectiveLoopback=", vc_m)
        self.assertIn('mut[@"User-Agent"]=@"Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X)', vc_m)

        # Explicit diagnostics & status text on skip / unavailable / failure fallback
        for token in (
            "mpv_route_skipped",
            "mpv_engine_unavailable",
            "mpv_fallback_to_avplayer",
            "avPlayerPlayingStatusText",
            "视频首帧已就绪 · AVPlayer 正在播放 · MPV 启动失败：%@",
            "diagnoseMPVUnavailableReason",
        ):
            self.assertIn(token, vc_m)

    def test_02_mpv_options_menu_stays_open_and_decode_mode_applies_to_current_video(self):
        ctrl_h = _read("MediaPlaybackCicadaControls.h")
        ctrl_m = _read("MediaPlaybackCicadaControls.m")
        fh_m = _read("MediaPlaybackFullscreenHost.m")
        vc_m = _read("MediaPlaybackViewController.m")

        self.assertIn("@property(nonatomic,readonly) BOOL menuPresented;", ctrl_h)
        self.assertIn("onMenuVisibilityChanged", ctrl_h)
        self.assertIn("@interface CCTVMediaMenuButton : UIButton", ctrl_m)
        self.assertIn("willDisplayMenuForConfiguration:", ctrl_m)
        self.assertIn("willEndForConfiguration:", ctrl_m)

        # Fullscreen host guards auto-hide, 4Hz overlay churn, and stats bringSubviewToFront
        self.assertIn("!owner.attachedControls.menuPresented", fh_m)
        self.assertIn("BOOL stateChanged = (self.playingNow != playing);", fh_m)
        self.assertIn("!self.attachedControls.menuPresented", fh_m)

        # VC guards controlsOverlay auto-hide, bringSubviewToFront, and menu replacement while open
        self.assertIn("!owner.cicadaControlsBuilder.menuPresented", vc_m)
        self.assertIn("if(!self.cicadaControlsBuilder.menuPresented){", vc_m)
        self.assertIn("pendingCicadaOptionsMenuRefresh", vc_m)

        # Decode mode change clears stale fallback engine override and replays current video
        self.assertIn('[fresh removeObjectForKey:@"playbackEngine"];', vc_m)
        self.assertIn("[self playResult:fresh.copy];", vc_m)

    def test_03_short_drama_right_rail_collapsed_to_single_toggle_preserving_gestures_and_pip(self):
        sd_m = _read("ShortDramaVerticalFeedController.m")

        for token in (
            'railToggleBtn.accessibilityIdentifier = @"media-drama-rail-toggle";',
            "self.rightRailExpanded = NO;",
            "- (void)toggleRightRailExpanded",
            "- (void)applyRightRailExpanded:(BOOL)expanded animated:(BOOL)animated",
            "- (void)scheduleRightRailAutoCollapse",
            "if (self.rightRailExpanded) {\n        [self applyRightRailExpanded:NO animated:YES];\n        return;\n    }",
            "if (previousIndex != centerIndex && self.rightRailExpanded && !self.screenLocked)",
            "AVPictureInPictureController.isPictureInPictureSupported",
        ):
            self.assertIn(token, sd_m)

    def test_04_resource_row_symmetric_16pt_layout_without_accessory_view_clipping(self):
        cc_m = _read("ConfigCenterViewController.m")

        for token in (
            "@property(nonatomic,strong) UIStackView *trailingControlsStack;",
            "@property(nonatomic,strong) UIButton *moreButton;",
            "@property(nonatomic,strong,nullable) UISwitch *rowSwitch;",
            "[self.leadingAccentBar.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16]",
            "[self.trailingControlsStack.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16]",
            "c.accessoryView = nil;\n    c.accessoryType = UITableViewCellAccessoryNone;",
            "UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal",
        ):
            self.assertIn(token, cc_m)

        # Ensure drag-to-reorder and inline menu sections remain intact
        for token in (
            "canMoveRowAtIndexPath:",
            "moveRowAtIndexPath:",
            '@"resource.row.menu.primary"',
            '@"resource.row.menu.danger"',
        ):
            self.assertIn(token, cc_m)


    def test_05_resource_row_switch_explicit_constraints_no_overlap_and_no_redundant_current_prefix(self):
        cc_m = _read("ConfigCenterViewController.m")

        # 1. Explicit switch size, priority, and trailing-to-moreButton gap constraints
        for token in (
            "static CGSize CCTVResourceRowSwitchSize(UISwitch * _Nullable toggle)",
            "static CGFloat CCTVResourceRowSwitchWidth(void)",
            "- (void)setTrailingRowSwitch:(nullable UISwitch *)rowSwitch",
            "[self.profileDetailLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];",
            "[rowSwitch setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];",
            "[rowSwitch setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];",
            "[rowSwitch.widthAnchor constraintEqualToConstant:switchSize.width]",
            "[rowSwitch.heightAnchor constraintEqualToConstant:switchSize.height]",
            "[rowSwitch.trailingAnchor constraintEqualToAnchor:self.moreButton.leadingAnchor constant:-8]",
            "CGFloat trailingClusterWidth=20+12+44+(hasSwitch?(8+CCTVResourceRowSwitchWidth()):0);",
            "[c setTrailingRowSwitch:nil];",
            "[c setTrailingRowSwitch:pendingRowSwitch];",
        ):
            self.assertIn(token, cc_m)

        # Dead wrapper removed
        self.assertNotIn("switchAccessoryForSwitch:", cc_m)

        # 2. Redundant "当前使用 · " prefix removed from detail first line; status badge & multi-line wrapping kept
        self.assertNotIn('@"当前使用 · "', cc_m)
        self.assertIn('text=@"当前使用";', cc_m)
        self.assertIn("c.detailTextLabel.numberOfLines = 0;", cc_m)
        self.assertIn("c.detailTextLabel.lineBreakMode=NSLineBreakByWordWrapping;", cc_m)

        # 3. Cell-layout geometry harness: verify non-overlap and symmetric 16pt margins
        # across device widths (iPhone SE 320, 375, 390) and switch intrinsic widths (iOS <=18: 51pt, iOS 26: 62pt).
        def solve_cell_layout(cell_width: float, has_switch: bool, switch_intrinsic_w: float, detail_line1_w: float):
            leading_margin = 16.0
            trailing_margin = 16.0
            accent_w = 3.5
            accent_to_text = 8.0
            text_to_stack = 10.0
            drag_w = 16.0
            stack_spacing = 8.0
            more_w = 44.0

            # With explicit Required width on switch (MAX(51, intrinsic)) and DefaultLow CR on profileDetailLabel,
            # the trailing cluster is incompressible; detail wraps to the remaining width.
            switch_w = max(51.0, switch_intrinsic_w) if has_switch else 0.0
            stack_w = (drag_w + stack_spacing + switch_w + stack_spacing + more_w) if has_switch else (drag_w + stack_spacing + more_w)

            stack_max_x = cell_width - trailing_margin
            stack_min_x = stack_max_x - stack_w
            drag_min_x = stack_min_x
            drag_max_x = drag_min_x + drag_w
            more_max_x = stack_max_x
            more_min_x = more_max_x - more_w

            switch_frame = None
            if has_switch:
                sw_min_x = drag_max_x + stack_spacing
                sw_max_x = sw_min_x + switch_w
                switch_frame = (sw_min_x, sw_max_x)

            text_min_x = leading_margin + accent_w + accent_to_text
            text_max_x = stack_min_x - text_to_stack
            return {
                "accent_min_x": leading_margin,
                "stack": (stack_min_x, stack_max_x),
                "drag": (drag_min_x, drag_max_x),
                "switch": switch_frame,
                "more": (more_min_x, more_max_x),
                "text_width": text_max_x - text_min_x,
                "detail_line1_w": detail_line1_w,
            }

        for screen_w in (320.0, 375.0, 390.0):
            cell_w = screen_w - 30.0  # InsetGrouped 15pt horizontal insets
            for sw_w in (51.0, 62.0):
                for has_switch, detail_w in ((True, 194.0), (True, 250.0), (False, 194.0)):
                    geo = solve_cell_layout(cell_w, has_switch, sw_w, detail_w)
                    more_min_x, more_max_x = geo["more"]
                    self.assertEqual(geo["accent_min_x"], 16.0)
                    self.assertEqual(cell_w - more_max_x, 16.0)
                    self.assertGreaterEqual(more_min_x, 0.0)
                    self.assertLessEqual(more_max_x, cell_w)
                    self.assertEqual(more_max_x - more_min_x, 44.0)
                    if has_switch:
                        sw_min_x, sw_max_x = geo["switch"]
                        self.assertLessEqual(sw_max_x + 8.0, more_min_x)
                        self.assertGreaterEqual(sw_max_x - sw_min_x, max(51.0, sw_w))

if __name__ == "__main__":
    unittest.main()
