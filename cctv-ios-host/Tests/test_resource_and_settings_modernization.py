import pathlib
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Sources"


def _read(name: str) -> str:
    return (SOURCES / name).read_text(encoding="utf-8")


class ResourceAndSettingsModernizationTests(unittest.TestCase):
    NEW_FILES = [
        "ConfigCenterViewController+ModernUI.h",
        "ConfigCenterViewController+ModernUI.m",
        "SettingsViewController+ModernUI.h",
        "SettingsViewController+ModernUI.m",
        "HostStorageBreakdownView.h",
        "HostStorageBreakdownView.m",
    ]

    def test_new_files_exist_and_obey_ui_hygiene(self):
        for fname in self.NEW_FILES:
            path = SOURCES / fname
            self.assertTrue(path.exists(), f"missing {fname}")
            text = path.read_text(encoding="utf-8")
            self.assertNotIn("UIBlurEffect", text, f"{fname} must not use UIBlurEffect")
            self.assertNotIn("UIAlertControllerStyleActionSheet", text, f"{fname} must use HostGlassActionSheetViewController")
            self.assertNotIn("@available(iOS 16", text, f"{fname} must support iOS 15+")
            self.assertNotIn("CoreImage", text, f"{fname} must not link CoreImage")

    def test_resource_page_modern_waves_wired(self):
        cfg = _read("ConfigCenterViewController.m")
        mod = _read("ConfigCenterViewController+ModernUI.m")

        # Wave 1: probe progress bar, retry-failed button, active filter chips
        self.assertIn('#import "ConfigCenterViewController+ModernUI.h"', cfg)
        self.assertIn("installModernResourceHeaderAccessoriesInDashboard:", cfg)
        self.assertIn("syncModernResourceProbeProgressCompleted:", cfg)
        self.assertIn("syncModernResourceActiveFilterChipsWithFailuresOnly:", cfg)
        self.assertIn("retryFailedResources", cfg)
        self.assertIn("resource.probe.progress", mod)
        self.assertIn("resource-quick.retry-failed", mod)
        self.assertIn("resource.active.filters", mod)

        # Wave 2: 4-section hierarchical context menu
        self.assertIn("resource.ctx.primary", cfg)
        self.assertIn("resource.ctx.display", cfg)
        self.assertIn("resource.ctx.tools", cfg)
        self.assertIn("resource.ctx.danger", cfg)

        # Wave 3: batch picker attention selection & drag-sort hint
        self.assertIn("selectAttentionRows", cfg)
        self.assertIn("选异常", cfg)
        self.assertIn("切回手动排序可拖拽", cfg)

    def test_settings_page_modern_waves_wired(self):
        settings = _read("SettingsViewController.m")
        mod = _read("SettingsViewController+ModernUI.m")
        breakdown = _read("HostStorageBreakdownView.m")

        # Wave 1: live collapsed section summaries & modified count badge
        self.assertIn('#import "SettingsViewController+ModernUI.h"', settings)
        self.assertIn("modern_liveSummarySubtitleForSection:", settings)
        self.assertIn("modern_modifiedCountInSection:", settings)

        # Wave 2: synonym search & modified-only category pill
        self.assertIn('@"id":@"modified"', settings)
        self.assertIn("modern_synonymKeywordsForRow:", settings)
        self.assertIn("modern_totalModifiedCountAcrossSections:", settings)

        # Wave 3: 3 scenario presets & storage breakdown / freed MB feedback
        self.assertIn("modern_presentPresetsSheetFromSourceView:", settings)
        self.assertIn("power_save", mod)
        self.assertIn("cinema_hq", mod)
        self.assertIn("diagnostics", mod)
        self.assertIn("settings.storage.breakdown", breakdown)
        self.assertIn("已清理缓存，释放", settings)

        # Wave 4: 2/3/4 channel columns, pinned channel cleanup, inline search history clear
        self.assertIn('@[@"2 列",@"3 列",@"4 列"]', settings)
        self.assertIn('@[@2,@3,@4]', settings)
        self.assertIn('@"clearPinnedChannels"', settings)
        self.assertIn("modern_confirmClearPinnedChannels", settings)
        self.assertIn("cctv.channelInlineSearchHistory.v1", settings)


if __name__ == "__main__":
    unittest.main()
