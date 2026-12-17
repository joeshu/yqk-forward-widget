import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Sources"


def read_src(name: str) -> str:
    return (SOURCES / name).read_text(encoding="utf-8")


class ResourcePagePolish20261201Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.cc = read_src("ConfigCenterViewController.m")
        cls.theme_h = read_src("HostTheme.h")
        cls.palette_m = read_src("HostThemePalette.m")
        cls.root_m = read_src("RootViewController.m")

    # --- BRIEF core assertions ---

    def test_filter_buttons_attached_before_scroll_width_constraint(self):
        for source, stack, scroll in [
            (self.cc, "kindStack", "kindScroll"),
            (read_src("MediaPlaybackQualityPanelView.m"), "qualityButtons", "qualityScroll"),
            (read_src("MediaPlaybackRoutePanelView.m"), "lineButtons", "lineScroll"),
        ]:
            with self.subTest(stack=stack):
                self.assertLess(source.index(f"[self.{stack} addArrangedSubview:button]"),
                                source.index(f"constraintLessThanOrEqualToAnchor:self.{scroll}.frameLayoutGuide.widthAnchor"))

    def test_01_p01_p28_header_actions_divider_and_accent_hierarchy(self):
        # P-01: + / ... vertical divider, + primary HostAccent(), ... secondary HostText()
        self.assertIn('topActionsDivider.accessibilityIdentifier=@"resource-action.divider";', self.cc)
        self.assertIn("[topActionsDivider.widthAnchor constraintEqualToConstant:0.5].active=YES;", self.cc)
        self.assertIn("[topActionsDivider.heightAnchor constraintEqualToConstant:20].active=YES;", self.cc)
        self.assertIn("config.baseForegroundColor=HostAccent();", self.cc)
        self.assertIn("moreConfig.baseForegroundColor=HostText();", self.cc)
        # P-28: compact header + matches accent tint
        self.assertIn("button.tintColor=(button==self.compactAdd)?HostAccent():HostText();", self.cc)

    def test_02_p02_p03_sort_button_sf_symbol_flat_surface_and_always_visible(self):
        # No Unicode ⇅ anywhere in ConfigCenterViewController.m
        self.assertNotIn("⇅", self.cc)
        self.assertIn('@"arrow.up.arrow.down"', self.cc)
        self.assertIn("self.sortFilterButton.layer.cornerRadius=8.0;", self.cc)
        self.assertNotIn("HostStyleGlassCard(self.sortFilterButton", self.cc)
        self.assertIn("self.resourceSearchField.rightViewMode=UITextFieldViewModeAlways;", self.cc)

    def test_03_p04_p05_p06_p07_p27_dashboard_hierarchy_and_copy(self):
        # P-04 & P-27: 3-tier attributed summary + probed/probeable coverage + lineSpacing
        self.assertIn("summaryPara.lineSpacing=4.0;", self.cc)
        self.assertIn('self.dashboardSummaryLabel.attributedText=summaryAttr;', self.cc)
        self.assertIn('@"已检测 %lu/%lu"', self.cc)
        self.assertIn('@"最近检测 %@ · 已检测 %lu/%lu"', self.cc)
        # P-05: health badge top-aligned to summary label
        self.assertIn(
            "[self.dashboardHealthBadge.topAnchor constraintEqualToAnchor:self.dashboardSummaryLabel.topAnchor]",
            self.cc,
        )
        self.assertNotIn(
            "[self.dashboardHealthBadge.centerYAnchor constraintEqualToAnchor:self.dashboardSummaryLabel.centerYAnchor]",
            self.cc,
        )
        # P-06: running services big integer + subtitle "运行服务 · 共 %lu"
        self.assertIn('@"运行服务 · 共 %lu"', self.cc)
        self.assertNotIn('[NSString stringWithFormat:@"%lu/%lu",(unsigned long)runningServices,(unsigned long)totalServices]', self.cc)
        # P-07: SF Symbol icons on quick actions, no ⚡ emoji anywhere
        self.assertNotIn("⚡", self.cc)
        self.assertIn('@"icon":@"terminal.fill"', self.cc)
        self.assertIn('@"icon":@"bolt.fill"', self.cc)
        self.assertIn('self.probingResources?@"测速中…":@"一键测速"', self.cc)

    def test_04_p08_p23_monotonic_surface_hierarchy_and_daylight_border(self):
        # P-08: dashboardCard uses HostCard() + subtle shadow; tiles HostNeutralSurface(); quick buttons HostRaisedSurface()
        self.assertIn("self.dashboardCard.backgroundColor=HostCard();", self.cc)
        self.assertIn("self.dashboardCard.layer.shadowOpacity=0.04;", self.cc)
        self.assertIn("tile.backgroundColor=HostNeutralSurface();", self.cc)
        self.assertIn("qBtn.backgroundColor=HostRaisedSurface();", self.cc)
        self.assertIn("tile.backgroundColor=active?HostSelectedSurface():HostNeutralSurface();", self.cc)
        # P-23: daylight borderAlpha raised to 0.12
        self.assertIn('@"borderAlpha":@0.12', self.palette_m)

    def test_05_p09_p10_p11_filter_pills_grid_height_and_no_text_shadow(self):
        # P-09: kindScroll leading aligned to 20pt grid
        self.assertIn(
            "[self.kindScroll.leadingAnchor constraintEqualToAnchor:self.resourceHeader.leadingAnchor constant:20]",
            self.cc,
        )
        self.assertIn(
            "[self.kindStack.trailingAnchor constraintEqualToAnchor:self.kindScroll.contentLayoutGuide.trailingAnchor constant:-20]",
            self.cc,
        )
        # P-10: pill height <= 40 (36pt base, 15pt Semibold, r=MIN(18, pillHeight/2))
        self.assertIn("CGFloat pillHeight=MAX(36,", self.cc)
        self.assertIn("MIN(18,pillHeight/2)", self.cc)
        self.assertNotIn("CGFloat pillHeight=MAX(44,", self.cc)
        # P-11: HostStylePillButton selected state has no text shadow
        self.assertIn("button.titleLabel.layer.shadowOpacity = 0;", self.theme_h)
        self.assertIn("button.titleLabel.layer.shadowRadius = 0;", self.theme_h)
        self.assertNotIn("button.titleLabel.layer.shadowOpacity=0.28;", self.theme_h)

    def test_06_p12_section_header_concise_and_20pt_grid(self):
        self.assertIn('return @"资源列表";', self.cc)
        self.assertIn("[label.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:20]", self.cc)
        self.assertIn("[label.trailingAnchor constraintEqualToAnchor:container.trailingAnchor constant:-20]", self.cc)

    def test_07_p13_p14_monochrome_detail_and_no_char_wrapping(self):
        # P-13: no inline color spam in attributedDetailForText
        self.assertNotIn('for(NSString *okWord in', self.cc)
        self.assertNotIn('for(NSString *warnWord in', self.cc)
        # P-14 / 1.103 P1: single-line truncating summary (no CharWrapping / no orphan wrap)
        self.assertNotIn("NSLineBreakByCharWrapping", self.cc)
        self.assertIn("detailPara.lineBreakMode=NSLineBreakByTruncatingTail;", self.cc)
        self.assertIn("c.detailTextLabel.numberOfLines = 1;", self.cc)
        self.assertIn("c.detailTextLabel.lineBreakMode=NSLineBreakByTruncatingTail;", self.cc)

    def test_08_p15_p16_p17_p18_p26_row_geometry_and_separator(self):
        # P-15: selected row keeps accent border, leadingAccentBar switches to neutral on current
        self.assertIn(
            "c.leadingAccentBar.backgroundColor=isCurrent?[HostSecondaryText() colorWithAlphaComponent:0.55]:",
            self.cc,
        )
        self.assertIn("if(isCurrent){c.layer.cornerRadius=12;c.layer.borderWidth=0.5;HostSetLayerBorderColor(c,[HostAccent() colorWithAlphaComponent:0.24]);", self.cc)
        # 1.103 P1: compact 2-line row with dragHandleView removed from trailingControlsStack (long-press drag preserved)
        self.assertIn(
            "[self.trailingControlsStack.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor]",
            self.cc,
        )
        self.assertIn("self.trailingControlsStack=[[UIStackView alloc] initWithArrangedSubviews:@[self.moreButton]];", self.cc)
        self.assertIn("self.tableView.dragInteractionEnabled = YES;", self.cc)
        # P-18: detailDivider completely removed
        self.assertNotIn("detailDivider", self.cc)
        # P-26: normal rows flat with insetGrouped singleLine separator
        self.assertIn("self.tableView.separatorStyle = UITableViewCellSeparatorStyleSingleLine;", self.cc)
        self.assertIn("c.layer.cornerRadius = 0;", self.cc)
        self.assertIn("c.layer.borderWidth = 0;", self.cc)

    def test_09_p19_p24_p25_unified_badges_and_sf_symbol_dots(self):
        # P-19: zero text bullet / warning glyphs in status/health badges
        self.assertNotIn("●", self.cc)
        self.assertNotIn("○", self.cc)
        self.assertNotIn("⚠", self.cc)
        self.assertIn("CCTVResourceSymbolBadgeText(", self.cc)
        # Unified badge font 10.5pt Semibold & cornerRadius 8.0
        for badge in ("protocolBadge", "latencyBadge", "statusBadge", "capabilityBadge", "dashboardHealthBadge"):
            self.assertIn(f"self.{badge}.layer.cornerRadius=8.0;", self.cc)
            self.assertIn(
                f"self.{badge}.font=HostMonospacedDigitFont(10.5,UIFontWeightSemibold,UIFontTextStyleCaption2);",
                self.cc,
            )

    def test_10_p20_p21_p22_tab_bar_and_daylight_accent_fill(self):
        # P-20: selected tab uses light tint surface + accent text (no solid red block)
        self.assertIn("configuration.background.backgroundColor=selected?HostSelectedSurface():UIColor.clearColor;", self.root_m)
        self.assertIn("configuration.baseForegroundColor=selected?HostAccent():HostSecondaryText();", self.root_m)
        # P-21: unselected tab raised to HostSecondaryText() & weight Medium vs Semibold
        self.assertIn(
            "[UIFont systemFontOfSize:11 weight:(selected?UIFontWeightSemibold:UIFontWeightMedium)]",
            self.root_m,
        )
        # F2: reloadThemeAppearance must use the same new tab style, not
        # re-apply the old solid-red style on every theme reload.
        self.assertIn(
            "cfg.baseForegroundColor=selected?HostAccent():HostSecondaryText();",
            self.root_m,
        )
        self.assertIn(
            "cfg.background.backgroundColor=selected?HostSelectedSurface():UIColor.clearColor;",
            self.root_m,
        )
        self.assertNotIn(
            "cfg.baseForegroundColor=selected?HostOnAccent():HostMutedText();",
            self.root_m,
        )
        # P-22: daylight independent accentFill (#A80722)
        self.assertIn('@"accentFill":@"#A80722"', self.palette_m)

    def test_11_1103_fixes_not_regressed(self):
        # 1.103 fix 1: safeAreaInsets.top on large & compact header
        self.assertIn(
            "HostStatusBarSafeTop(self.view,MAX(self.statusBarSafeInset,self.view.safeAreaInsets.top))+4;",
            self.cc,
        )
        # 1.103 fix 2: protocolBadge compression/hugging Required + short runtime JS/PY/Node
        self.assertIn(
            "[self.protocolBadge setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];",
            self.cc,
        )
        self.assertIn(
            "[self.protocolBadge setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];",
            self.cc,
        )
        self.assertIn('[rtLower isEqualToString:@"javascript"]?@"JS"', self.cc)
        # Line budget check
        self.assertLessEqual(len(self.root_m.splitlines()), 1800)


if __name__ == "__main__":
    unittest.main()
