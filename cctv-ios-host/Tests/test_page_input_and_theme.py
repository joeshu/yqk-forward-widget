from pathlib import Path
import unittest

SOURCES = Path(__file__).resolve().parents[1] / "Sources"


class PageInteractionTests(unittest.TestCase):
    def test_composition_guard_precedes_filter_or_cancel(self):
        for page, callback, effect in [
            ("RootViewController+Catalog", "updateSearchResultsForSearchController:", "self.query ="),
            ("EPGViewController", "updateSearchResultsForSearchController:", "[self filterDate]"),
            ("SettingsViewController", "settingsSearchChanged:(UITextField *)sender {", "[self applyCategoryFilter]"),
            ("MediaGlobalSearchViewController", "textDidChange:(NSString *)searchText {", "[self cancelSearch]"),
            ("ServicesViewController", "updateSearchResultsForSearchController:", "[self refresh]"),
            ("LogCenterViewController", "textDidChange:(NSString *)searchText {", "[self applyFilter]"),
            ("RuntimeDiagnosticsViewController", "textDidChange:(NSString *)searchText {", "[self applyEventCategoryFilter]"),
            ("MediaAdaptationMonitor", "textDidChange:(NSString *)searchText {", "[self reloadMonitorData]"),
        ]:
            with self.subTest(page=page):
                source = (SOURCES / (page + ".m")).read_text()
                body = source.rsplit(callback, 1)[1].split("\n- (", 1)[0]
                self.assertLess(body.index("markedTextRange"), body.index(effect))

    def test_settings_appearance_refresh_does_not_switch_window_style(self):
        source = (SOURCES / "SettingsViewController.m").read_text()
        refresh = source.split("- (void)reloadThemeAppearance {", 1)[1].split("\n}", 1)[0]
        self.assertNotIn("HostApplyThemeToWindow", refresh)
        self.assertEqual(refresh.count("[self.table reloadData]"), 1)
